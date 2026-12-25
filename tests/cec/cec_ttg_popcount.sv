// Formal CEC miter for rtl/common/ttg_popcount.sv (Wallace 3:2 CSA compressor tree)
// Proves exhaustive equivalence against inductive mathematical Hamming-weight specification
// (divide-and-conquer binary sum: w(x||y) = w(x) + w(y), w(b) = b) across every chip width: N = 8, 16, 24, 64, 128.
`default_nettype none

module cec_pop_ref #(
  parameter int N  = 64,
  parameter int CW = $clog2(N + 1)
) (
  input  logic [N-1:0]  bits,
  output logic [CW-1:0] count
);
  if (N <= 1) begin : g_base
    assign count = CW'(bits[0]);
  end else begin : g_rec
    localparam int NLO = N / 2;
    localparam int NHI = N - NLO;
    localparam int WLO = $clog2(NLO + 1);
    localparam int WHI = $clog2(NHI + 1);
    logic [WLO-1:0] c_lo;
    logic [WHI-1:0] c_hi;
    cec_pop_ref #(.N(NLO), .CW(WLO)) u_lo (.bits(bits[NLO-1:0]), .count(c_lo));
    cec_pop_ref #(.N(NHI), .CW(WHI)) u_hi (.bits(bits[N-1:NLO]), .count(c_hi));
    assign count = CW'(c_lo) + CW'(c_hi);
  end
endmodule

module cec_ttg_popcount #(
  parameter int N  = 64,
  parameter int CW = $clog2(N + 1)
) (
  input  logic [N-1:0] bits,
  output logic         trigger
);
  (* keep *) logic assume_ok;
  logic [CW-1:0] dut_cnt, ref_cnt;

  ttg_popcount #(.N(N), .CW(CW)) u_dut (.bits(bits), .count(dut_cnt));
  cec_pop_ref  #(.N(N), .CW(CW)) u_ref (.bits(bits), .count(ref_cnt));

  assign assume_ok = 1'b1;
  assign trigger   = (dut_cnt != ref_cnt);
endmodule

`default_nettype wire
