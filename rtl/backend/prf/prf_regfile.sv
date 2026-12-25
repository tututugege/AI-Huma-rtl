// Ref: back-end/Prf.cpp  class Prf  reg_file[] / seq
`default_nettype none

// Physical register storage: NREG x XLEN_BITS partitioned into NBANK independent banks of NREG/NBANK entries,
// each with BANK_NRD asynchronous 2-stage one-hot read ports (8:1 -> 8:1 driven by pre-decoded bank_rd_lo/hi).
// Accepts narrow LANES write-back ports directly (eliminating 256 x 64b inter-module bus) with 2x(4->16)
// factored write-address pre-decode. Keeps flat reg_file_q[NREG] name for core_public.vlt / core_tb observation.
module prf_regfile import ttg_cfg_pkg::*; #(
  parameter int LANES        = WB_LANES,
  parameter int NREG         = PRF_NUM,
  parameter int NBANK        = PRF_BANK_NUM,
  parameter int BANK_NRD     = PRF_BANK_RD_PORTS,
  parameter bit PRE_IN_RANGE = 1'b0,
  parameter int ROW_W        = $clog2(NREG / NBANK),
  parameter int ROW_LO_W     = ROW_W / 2,
  parameter int ROW_HI_W     = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N     = 1 << ROW_LO_W,
  parameter int ROW_HI_N     = 1 << ROW_HI_W
) (
  input  logic                                clk,
  input  logic                                rst_n,
  input  logic [LANES-1:0]                    wb_wen,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: MSB unused when PRE_IN_RANGE == 1 (pre-qualified in prf_wb_pipe)
  input  logic [PRF_IDX_WIDTH-1:0]            wb_dest_preg [LANES],
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0]                wb_result    [LANES],
  input  logic [NBANK*BANK_NRD*ROW_LO_N-1:0]  bank_rd_lo,
  input  logic [NBANK*BANK_NRD*ROW_HI_N-1:0]  bank_rd_hi,
  output logic [NBANK*BANK_NRD*XLEN_BITS-1:0] bank_rd_data
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [PRF_IDX_WIDTH-1:0]            rvfi_rd_preg  [COMMIT_WIDTH],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [XLEN_BITS-1:0]                rvfi_rd_rdata [COMMIT_WIDTH]
`endif
`endif
);

  localparam int INT_W   = $clog2(NREG);
  localparam int WR_LO_W = INT_W / 2;
  localparam int WR_HI_W = INT_W - WR_LO_W;
  localparam int WR_LO_N = 1 << WR_LO_W;
  localparam int WR_HI_N = (NREG + WR_LO_N - 1) / WR_LO_N;

  logic [XLEN_BITS-1:0] reg_file_q [NREG];

  // Factored 2x(4->16) write-address pre-decode per lane (eliminates NREG x LANES 9-bit comparator grid)
  logic [LANES-1:0][WR_LO_N-1:0] wb_dec_lo;
  logic [LANES-1:0][WR_HI_N-1:0] wb_dec_hi;
  for (genvar l = 0; l < LANES; l++) begin : g_wdec
    logic wb_in_range;
    if (PRE_IN_RANGE) begin : g_pre
      assign wb_in_range = wb_wen[l];
    end else begin : g_chk
      assign wb_in_range = wb_wen[l] && (wb_dest_preg[l] < PRF_IDX_WIDTH'(NREG));
    end
    for (genvar d = 0; d < WR_LO_N; d++) begin : g_lo
      assign wb_dec_lo[l][d] = wb_in_range && (wb_dest_preg[l][WR_LO_W-1:0] == WR_LO_W'(d));
    end
    for (genvar d = 0; d < WR_HI_N; d++) begin : g_hi
      assign wb_dec_hi[l][d] = (wb_dest_preg[l][WR_LO_W +: WR_HI_W] == WR_HI_W'(d));
    end
  end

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

  // Each register has its own write enable; at most one lane targets a physical register per cycle.
  // Writes to p0 are harmless because every read of p0 returns 0; reset value 0 kept.
  for (genvar p = 0; p < NREG; p++) begin : g_reg
    localparam logic [INT_W-1:0] P_IDX = INT_W'(p);
    localparam int P_LO = int'(P_IDX[WR_LO_W-1:0]);
    localparam int P_HI = int'(P_IDX[WR_LO_W +: WR_HI_W]);
    logic [LANES-1:0]     lane_hits;
    logic [XLEN_BITS-1:0] wdata;
    for (genvar l = 0; l < LANES; l++) begin : g_hit
      assign lane_hits[l] = wb_dec_lo[l][P_LO] & wb_dec_hi[l][P_HI];
    end
    ttg_onehot_mux #(.N(LANES), .W(XLEN_BITS)) u_wdata (.sel(lane_hits), .data(wb_result), .out(wdata));
    always_ff @(posedge clk) begin
      if (!rst_n)          reg_file_q[p] <= '0;
      else if (|lane_hits) reg_file_q[p] <= wdata;
    end
  end

`ifdef RVFI
`ifndef SYNTHESIS
  always_comb begin
    for (int k = 0; k < COMMIT_WIDTH; k++) begin
      if (rvfi_rd_preg[k] < PRF_IDX_WIDTH'(NREG))
        rvfi_rd_rdata[k] = reg_file_q[rvfi_rd_preg[k][INT_W-1:0]];
      else
        rvfi_rd_rdata[k] = '0;
    end
  end
`endif
`endif

endmodule

`default_nettype wire
