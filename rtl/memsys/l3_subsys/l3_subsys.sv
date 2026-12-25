`default_nettype none
// Ref: docs/modules/l3_async_cdc.md  Physical L3 subsystem wrapper (l3_cache + clk_uncore reset sweep)
// Encapsulates the 16 MiB 4-slice Shared L3 (l3_cache) as an independent physical P&R partition.
// - L3_ASYNC_EN=0: passes clk/rst_n/rst_sw_addr directly to u_l3 (0-cycle compatible with main).
// - L3_ASYNC_EN=1: clk is clk_uncore and rst_n is raw/async uncore reset; runs its own 2-FF
//   reset synchronizer and clk_uncore-domain ttg_rst_sweep so clk_core rst_sw_addr never crosses
//   asynchronously into the 132 L3 SRAM macros.
module l3_subsys
  import ttg_cfg_pkg::PA_BITS;
  import ttg_sram_pkg::*;
#(
  parameter bit L3_ASYNC_EN = 1'b0
) (
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic                     dft_test_mode,
`ifdef VERILATOR
  input  logic                     dft_scan_en = 1'b0,
`else
  input  logic                     dft_scan_en,
`endif
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg    = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  output logic                     l3_rst_n_o,
  output logic                     l3_init_done_o,
  // Upstream 256-bit AXI4 Slave port (facing axi4_async_bridge / L2)
  input  logic               up_arvalid,
  input  logic [5:0]         up_arid,
  input  logic [PA_BITS-1:0] up_araddr,
  input  logic [7:0]         up_arlen,
  input  logic               up_rready,
  input  logic               up_awvalid,
  input  logic [5:0]         up_awid,
  input  logic [PA_BITS-1:0] up_awaddr,
  input  logic [7:0]   up_awlen,
  input  logic         up_wvalid,
  input  logic [255:0] up_wdata,
  input  logic [31:0]  up_wstrb,
  input  logic         up_wlast,
  input  logic         up_bready,
  output logic         up_arready,
  output logic         up_rvalid,
  output logic [5:0]   up_rid,
  output logic [255:0] up_rdata,
  output logic         up_rlast,
  output logic         up_awready,
  output logic         up_wready,
  output logic         up_bvalid,
  output logic [5:0]   up_bid,
  output logic [1:0]   up_bresp,
  // Downstream 256-bit AXI4 Master port (facing DDR / soc_xbar)
  input  logic         d_arready,
  input  logic         d_rvalid,
  input  logic [5:0]   d_rid,
  input  logic [255:0] d_rdata,
  input  logic         d_awready,
  input  logic         d_wready,
  input  logic         d_bvalid,
  input  logic [5:0]   d_bid,
  input  logic [1:0]   d_bresp,
  output logic               d_arvalid,
  output logic [5:0]         d_arid,
  output logic [PA_BITS-1:0] d_araddr,
  output logic [7:0]         d_arlen,
  output logic               d_rready,
  output logic               d_awvalid,
  output logic [5:0]         d_awid,
  output logic [PA_BITS-1:0] d_awaddr,
  output logic [7:0]   d_awlen,
  output logic         d_wvalid,
  output logic [255:0] d_wdata,
  output logic [31:0]  d_wstrb,
  output logic         d_wlast,
  output logic         d_bready
);

  logic                     l3_rst_n_int;
  logic [SRAM_SWEEP_AW-1:0] l3_sw_addr_int;

  if (L3_ASYNC_EN) begin : g_async_rst
    (* async_reg = "true" *) logic [1:0] rst_sync_q;
    logic sync_rst_n;
    logic swept_rst_n;
    logic sweep_done;

    always_ff @(posedge clk or negedge rst_n) begin
      if (!rst_n) rst_sync_q <= 2'b00;
      else        rst_sync_q <= {rst_sync_q[0], 1'b1};
    end

    assign sync_rst_n = rst_sync_q[1];

    ttg_rst_sweep u_l3_rst_sweep (
      .clk       (clk),
      .rst_n_i   (sync_rst_n),
      .rst_n_o   (swept_rst_n),
      .sw_addr_o (l3_sw_addr_int),
      .init_done (sweep_done)
    );

    logic dft_rst_bypass;
    assign dft_rst_bypass = dft_test_mode || dft_scan_en;
    assign l3_rst_n_int   = dft_rst_bypass ? sync_rst_n : swept_rst_n;
    assign l3_rst_n_o     = l3_rst_n_int;
    assign l3_init_done_o = dft_rst_bypass ? sync_rst_n : sweep_done;

    logic unused_ext_sw;
    assign unused_ext_sw = &{1'b0, rst_sw_addr};
  end else begin : g_sync_rst
    assign l3_rst_n_int   = rst_n;
    assign l3_sw_addr_int = rst_sw_addr;
    assign l3_rst_n_o     = rst_n;
    assign l3_init_done_o = rst_n;

    logic unused_dft;
    assign unused_dft = &{1'b0, dft_test_mode, dft_scan_en};
  end

  l3_cache u_l3 (
    .clk         (clk),
    .rst_n       (l3_rst_n_int),
    .rst_sw_addr (l3_sw_addr_int),
    .sram_cfg    (sram_cfg),
    .up_arvalid, .up_arid, .up_araddr, .up_arlen, .up_rready,
    .up_awvalid, .up_awid, .up_awaddr, .up_awlen,
    .up_wvalid, .up_wdata, .up_wstrb, .up_wlast, .up_bready,
    .up_arready, .up_rvalid, .up_rid, .up_rdata, .up_rlast,
    .up_awready, .up_wready, .up_bvalid, .up_bid, .up_bresp,
    .d_arready, .d_rvalid, .d_rid, .d_rdata,
    .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid, .d_arid, .d_araddr, .d_arlen, .d_rready,
    .d_awvalid, .d_awid, .d_awaddr, .d_awlen,
    .d_wvalid, .d_wdata, .d_wstrb, .d_wlast, .d_bready
  );

endmodule
`default_nettype wire
