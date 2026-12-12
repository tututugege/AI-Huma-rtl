// Ref: back-end/Prf.cpp  class Prf  reg_file[] / seq
`default_nettype none

// Physical register storage: NREG x XLEN_BITS partitioned into NBANK independent banks of NREG/NBANK entries,
// each with BANK_NRD asynchronous 2-stage one-hot read ports (8:1 -> 8:1 driven by pre-decoded bank_rd_lo/hi).
// Keeps flat reg_file_q[NREG] name for core_public.vlt / core_tb architectural observation.
module prf_regfile import ttg_cfg_pkg::*; #(
  parameter int NREG     = PRF_NUM,
  parameter int NBANK    = PRF_BANK_NUM,
  parameter int BANK_NRD = PRF_BANK_RD_PORTS,
  parameter int ROW_W    = $clog2(NREG / NBANK),
  parameter int ROW_LO_W = ROW_W / 2,
  parameter int ROW_HI_W = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N = 1 << ROW_LO_W,
  parameter int ROW_HI_N = 1 << ROW_HI_W
) (
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [NREG-1:0]                     reg_wr_en,
  input  logic [XLEN_BITS-1:0]                reg_wr_data  [NREG],
  input  logic [NBANK*BANK_NRD*ROW_LO_N-1:0]  bank_rd_lo,
  input  logic [NBANK*BANK_NRD*ROW_HI_N-1:0]  bank_rd_hi,
  output logic [NBANK*BANK_NRD*XLEN_BITS-1:0] bank_rd_data
);

  logic [XLEN_BITS-1:0] reg_file_q [NREG];

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    for (genvar k = 0; k < BANK_NRD; k++) begin : g_rd
      localparam int BK = b * BANK_NRD + k;
      logic [XLEN_BITS-1:0] grp_data [ROW_HI_N];
      for (genvar hi = 0; hi < ROW_HI_N; hi++) begin : g_hi
        logic [XLEN_BITS-1:0] grp_in [ROW_LO_N];
        for (genvar lo = 0; lo < ROW_LO_N; lo++) begin : g_lo
          assign grp_in[lo] = reg_file_q[(hi * ROW_LO_N + lo) * NBANK + b];
        end
        ttg_onehot_mux #(.N(ROW_LO_N), .W(XLEN_BITS)) u_lo (
          .sel  (bank_rd_lo[BK * ROW_LO_N +: ROW_LO_N]),
          .data (grp_in),
          .out  (grp_data[hi])
        );
      end
      ttg_onehot_mux #(.N(ROW_HI_N), .W(XLEN_BITS)) u_hi (
        .sel  (bank_rd_hi[BK * ROW_HI_N +: ROW_HI_N]),
        .data (grp_data),
        .out  (bank_rd_data[BK * XLEN_BITS +: XLEN_BITS])
      );
    end
  end

  // Each register has its own write enable; reset value 0 kept (x0 and never-written registers read 0)
  for (genvar p = 0; p < NREG; p++) begin : g_reg
    always_ff @(posedge clk) begin
      if (!rst_n)            reg_file_q[p] <= '0;
      else if (reg_wr_en[p]) reg_file_q[p] <= reg_wr_data[p];
    end
  end

endmodule

`default_nettype wire
