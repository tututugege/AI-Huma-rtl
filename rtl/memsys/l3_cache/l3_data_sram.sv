`default_nettype none
// Ref: axi-interconnect-kit/axi_interconnect/AXI_L3.cpp (AXI_L3::Slice)
// Single-way 4096x512 TRUE 6T 1RW L3 Data SRAM wrapper (MASK_W=1, no reset sweep, with .LS Light Sleep):
// - Under SYNTH_SMIC12_SRAM: instantiates 2x sm12_ehdsram_4096x256_wm with .WEM tied high locally at macro pins
//   (eliminating 8,192 slice-level WEM wires) and .LS driven by registered ls_i (gated low during !rst_n).
// - Under Verilator sim / Yosys: clean 1D array inferred as $mem_v2 with SVA asserting en |-> !ls_eff.
module l3_data_sram import ttg_sram_pkg::*; #(
  parameter int DEPTH = 4096,
  parameter int WIDTH = 512
) (
  input  logic                     clk,
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: only consumed in SYNTH_SMIC12_SRAM and sim SVA
  input  logic                     rst_n,
  input  logic                     ls_i,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                     en,
  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] addr,
  input  logic [WIDTH-1:0]         wdata,
  output logic [WIDTH-1:0]         rdata,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG
`else
  input  sram_cfg_t                sram_cfg
`endif
);

  /* verilator lint_off UNUSEDSIGNAL */
  logic ls_eff;
  /* verilator lint_on UNUSEDSIGNAL */
  assign ls_eff = rst_n ? ls_i : 1'b0;

`ifdef SYNTH_SMIC12_SRAM
  if (DEPTH == 4096) begin : g_4096x256_wm
    localparam int NT = (WIDTH + 255) / 256;
    for (genvar t = 0; t < NT; t++) begin : g_t
      localparam int LO = t * 256;
      localparam int SW = ((LO + 256) <= WIDTH) ? 256 : (WIDTH - LO);
      logic [255:0] d_p, q_p;
      always_comb begin
        d_p = '0;
        d_p[SW-1:0] = wdata[LO +: SW];
      end
      sm12_ehdsram_4096x256_wm u_macro (
        .CLK(clk), .ME(en), .WE(we), .ADR(addr), .D(d_p), .WEM({256{1'b1}}), .Q(q_p),
        .TEST1(sram_cfg.test1), .TEST_RNM(1'b0), .RME(sram_cfg.rme), .RM(sram_cfg.rm),
        .WA(3'd0), .WPULSE(3'd0), .LS(ls_eff), .BC1(1'b0), .BC2(1'b0)
      );
      assign rdata[LO +: SW] = q_p[SW-1:0];
    end
  end
`else
  logic [WIDTH-1:0] mem_q [DEPTH];
  logic [WIDTH-1:0] rdata_q;

  always_ff @(posedge clk) begin
    if (en) begin
      if (we) mem_q[addr] <= wdata;
      else    rdata_q     <= mem_q[addr];
    end
  end

  assign rdata = rdata_q;
  logic unused_sram_cfg;
  assign unused_sram_cfg = ^sram_cfg;

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) en |-> !ls_eff);
`endif
`endif

endmodule
`default_nettype wire
