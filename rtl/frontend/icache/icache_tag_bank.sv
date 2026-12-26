// Ref: front-end/icache/icache_top.cpp  ICacheTop (single-bank synchronous 1RW Tag SRAM + FF Valid leaf)
`default_nettype none

// Single-bank (Even or Odd) Tag + Valid storage leaf for icache_arr (S4a).
// - Tag array: strict single-port synchronous 1RW SRAM (128x96b, MASK_W=4 -> 2x sm12_hsrf_128x64_wm in 12nm).
// - Valid bits: lightweight packed FF (128x4b = 512 FFs) to preserve 1-cycle reset and FENCE.I invalidation.
// - Tracks 1-cycle synchronous read output validity/row (rd_v_q, rd_row_q) with SVA !(re && we).
module icache_tag_bank import ttg_sram_pkg::*; #(
  parameter int DEPTH = 128,
  parameter int WAYS  = 4,
  parameter int TAG_W = 24,
  parameter int ROW_W = $clog2(DEPTH),
  parameter int WAY_W = $clog2(WAYS)
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  input  logic                     inv_all,
  // Single 1RW synchronous Tag SRAM port (re and we are strictly mutually exclusive)
  input  logic                     re,
  input  logic [ROW_W-1:0]         r_row,
  input  logic                     we,
  input  logic [ROW_W-1:0]         w_row,
  input  logic [WAY_W-1:0]         w_way,
  input  logic [TAG_W-1:0]         w_tag,
  // Synchronous Tag SRAM read outputs (valid on cycle T when re && !we was asserted at posedge T-1 -> T)
  output logic [WAYS*TAG_W-1:0]    rd_tags,
  output logic                     rd_v,
  output logic [ROW_W-1:0]         rd_row,
  // Combinational lightweight FF Valid read ports (A/B demand + has_invalid, FDIP peek, FDIP fill)
  input  logic [ROW_W-1:0]         ab_row,
  output logic [WAYS-1:0]          ab_valid,
  input  logic [ROW_W-1:0]         fp_row,
  output logic [WAYS-1:0]          fp_valid,
  input  logic [ROW_W-1:0]         fw_row,
  output logic [WAYS-1:0]          fw_valid
);

  logic [DEPTH-1:0][WAYS-1:0] valid_q;
  logic                       rd_v_q;
  logic [ROW_W-1:0]           rd_row_q;
  logic [WAYS-1:0]            wmask;
  logic [WAYS*TAG_W-1:0]      wdata;

  assign wmask = WAYS'(1) << w_way;
  assign wdata = {WAYS{w_tag}};

  ttg_sram_1rw #(
    .DEPTH  (DEPTH),
    .WIDTH  (WAYS * TAG_W),
    .MASK_W (WAYS),
    .TAG    ("ICACHE_TAG")
  ) u_tag_sram (
    .clk         (clk),
    .rst_n       (rst_n),
    .rst_sw_addr (rst_sw_addr),
    .en          (re || we),
    .we          (we),
    .addr        (we ? w_row : r_row),
    .wdata       (wdata),
    .wmask       (wmask),
    .rdata       (rd_tags),
    .sram_cfg    (sram_cfg)
  );

  // Hold rd_v_q/rd_row_q and SRAM Q when !re && !we && !inv_all (ME=0 holds Q in sm12_hsrf_128x64_wm).
  always_ff @(posedge clk) begin
    if (!rst_n || inv_all) begin
      rd_v_q   <= 1'b0;
      rd_row_q <= '0;
    end else if (we) begin
      rd_v_q   <= 1'b0;
    end else if (re) begin
      rd_v_q   <= 1'b1;
      rd_row_q <= r_row;
    end
  end

  assign rd_v   = rd_v_q;
  assign rd_row = rd_row_q;

  // Packed valid_q resets / invalidates all entries in 1 cycle without inferring a 128-write-port $mem_v2
  always_ff @(posedge clk) begin
    if (!rst_n || inv_all) begin
      valid_q <= '0;
    end else if (we) begin
      valid_q[w_row][w_way] <= 1'b1;
    end
  end

  assign ab_valid = valid_q[ab_row];
  assign fp_valid = valid_q[fp_row];
  assign fw_valid = valid_q[fw_row];

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) !(re && we));
`endif

endmodule

`default_nettype wire
