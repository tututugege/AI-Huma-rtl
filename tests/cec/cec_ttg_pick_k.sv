// Formal CEC miter for rtl/common/ttg_pick_k.sv (Sklansky prefix saturating K-way picker)
// Proves exhaustive equivalence against naive sequential K-lowest-set-bit specification.
`default_nettype none

module cec_ttg_pick_k #(
  parameter int N = 64,
  parameter int K = 8
) (
  input  logic [N-1:0] req,
  output logic         trigger
);
  (* keep *) logic assume_ok;
  logic [N-1:0] dut_oh [K], ref_oh [K];
  logic [K-1:0] dut_v, ref_v;

  ttg_pick_k #(.N(N), .K(K)) u_dut (.req(req), .pick_oh(dut_oh), .valid(dut_v));

  always_comb begin
    int cnt;
    cnt   = 0;
    ref_v = '0;
    for (int k = 0; k < K; k++) ref_oh[k] = '0;
    for (int i = 0; i < N; i++) begin
      if (req[i]) begin
        if (cnt < K) begin
          ref_oh[cnt][i] = 1'b1;
          ref_v[cnt]     = 1'b1;
        end
        cnt = cnt + 1;
      end
    end
  end

  logic mismatch;
  always_comb begin
    mismatch = (dut_v != ref_v);
    for (int k = 0; k < K; k++) begin
      if (dut_oh[k] != ref_oh[k]) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
