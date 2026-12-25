// Formal CEC miter for rtl/common/ttg_onehot_to_idx.sv (bit-OR index encoder)
// Proves exhaustive equivalence against loop encoder under $onehot0(onehot).
`default_nettype none

module cec_ttg_onehot_to_idx #(
  parameter int N    = 64,
  parameter int IDXW = (N > 1) ? $clog2(N) : 1
) (
  input  logic [N-1:0] onehot,
  output logic         trigger
);
  (* keep *) logic assume_ok;
  logic [IDXW-1:0] dut_idx, ref_idx;

  ttg_onehot_to_idx #(.N(N), .IDXW(IDXW)) u_dut (.onehot(onehot), .idx(dut_idx));

  // Precondition: at most one bit set (onehot & (onehot - 1) == 0)
  assign assume_ok = ((onehot & (onehot - N'(1))) == '0);

  always_comb begin
    ref_idx = '0;
    for (int i = 0; i < N; i++) begin
      if (onehot[i]) ref_idx = IDXW'(i);
    end
  end

  assign trigger = assume_ok && (dut_idx != ref_idx);
endmodule

`default_nettype wire
