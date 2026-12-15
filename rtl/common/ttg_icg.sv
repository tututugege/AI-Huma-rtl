`default_nettype none
// Ref: docs/modules/common.md (standard integrated clock-gating primitive)
// Standard negative-level latch + AND integrated clock-gating cell (ICG):
// - Keeps clk_o running during reset (!rst_n) so synchronous resets propagate cleanly;
// - Bypasses functional enable during DFT scan shift (te_i = dft_scan_en);
// - Standard synthesis tools (Synopsys DC / ICC2) infer a foundry ICG cell directly from
//   the active-low transparent latch + AND gate structure.
module ttg_icg (
  input  logic clk_i,
  input  logic rst_n,
  input  logic en_i,
  input  logic te_i,
  output logic clk_o
);

  logic en_eff;
  logic en_lat_q;

  assign en_eff = en_i || te_i || !rst_n;

  always_latch begin
    if (!clk_i) begin
      en_lat_q = en_eff;
    end
  end

  assign clk_o = clk_i & en_lat_q;

endmodule
`default_nettype wire
