// Formal CEC miter for rtl/common/ttg_first_set.sv (Kogge-Stone log-depth prefix OR)
// Proves exhaustive equivalence against sequential lowest-set-bit specification for N = 4, 8, 16, 24, 64.
`default_nettype none

module cec_ttg_first_set #(
  parameter int N = 64
) (
  input  logic [N-1:0] req,
  output logic         trigger
);
  (* keep *) logic assume_ok;
  logic [N-1:0] dut_oh, ref_oh;
  logic         dut_any, ref_any;

  ttg_first_set #(.N(N)) u_dut (.req(req), .onehot(dut_oh), .any(dut_any));

  always_comb begin
    logic found;
    ref_oh  = '0;
    found   = 1'b0;
    for (int i = 0; i < N; i++) begin
      if (!found && req[i]) begin
        ref_oh[i] = 1'b1;
        found     = 1'b1;
      end
    end
    ref_any = found;
  end

  assign assume_ok = 1'b1;
  assign trigger   = (dut_oh != ref_oh) || (dut_any != ref_any);
endmodule

`default_nettype wire
