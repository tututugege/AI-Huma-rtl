// Formal CEC miter for rtl/common/ttg_onehot_mux.sv (heap-ordered balanced binary OR tree)
// Proves exhaustive equivalence against linear AND-OR reference for arbitrary sel (even multi-hot / zero).
`default_nettype none

module cec_ttg_onehot_mux #(
  parameter int N = 64,
  parameter int W = 64
) (
  input  logic [N-1:0]   sel,
  input  logic [N*W-1:0] data_flat,
  output logic           trigger
);
  (* keep *) logic assume_ok;
  logic [W-1:0] data [N];
  logic [W-1:0] dut_out, ref_out;

  for (genvar i = 0; i < N; i++) begin : g_unp
    assign data[i] = data_flat[i*W +: W];
  end

  ttg_onehot_mux #(.N(N), .W(W)) u_dut (.sel(sel), .data(data), .out(dut_out));

  always_comb begin
    ref_out = '0;
    for (int i = 0; i < N; i++) begin
      if (sel[i]) ref_out = ref_out | data[i];
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = (dut_out != ref_out);
endmodule

`default_nettype wire
