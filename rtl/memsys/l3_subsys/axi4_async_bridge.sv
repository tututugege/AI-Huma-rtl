`default_nettype none
// Ref: docs/modules/l3_async_cdc.md  5-channel 256-bit AXI4 asynchronous CDC bridge
// Bridges AR/AW/W (s_clk -> m_clk) and R/B (m_clk -> s_clk) across independent clock domains
// using five Gray-code ttg_async_fifo instances. When BYPASS=1, collapses to 0-cycle wires.
module axi4_async_bridge #(
  parameter bit BYPASS      = 1'b0,
  parameter int ID_W        = 6,
  parameter int ADDR_W      = ttg_cfg_pkg::PA_BITS,
  parameter int DATA_W      = 256,
  parameter int FIFO_DEPTH  = 8,
  parameter int SYNC_STAGES = 2
) (
  // Upstream slave port (master-facing, e.g. L2 in clk_core domain)
  input  logic                s_clk,
  input  logic                s_rst_n,
  input  logic                s_arvalid,
  output logic                s_arready,
  input  logic [ID_W-1:0]     s_arid,
  input  logic [ADDR_W-1:0]   s_araddr,
  input  logic [7:0]          s_arlen,
  output logic                s_rvalid,
  input  logic                s_rready,
  output logic [ID_W-1:0]     s_rid,
  output logic [DATA_W-1:0]   s_rdata,
  output logic                s_rlast,
  input  logic                s_awvalid,
  output logic                s_awready,
  input  logic [ID_W-1:0]     s_awid,
  input  logic [ADDR_W-1:0]   s_awaddr,
  input  logic [7:0]          s_awlen,
  input  logic                s_wvalid,
  output logic                s_wready,
  input  logic [DATA_W-1:0]   s_wdata,
  input  logic [DATA_W/8-1:0] s_wstrb,
  input  logic                s_wlast,
  output logic                s_bvalid,
  input  logic                s_bready,
  output logic [ID_W-1:0]     s_bid,
  output logic [1:0]          s_bresp,
  // Downstream master port (slave-facing, e.g. L3 in clk_uncore domain)
  input  logic                m_clk,
  input  logic                m_rst_n,
  output logic                m_arvalid,
  input  logic                m_arready,
  output logic [ID_W-1:0]     m_arid,
  output logic [ADDR_W-1:0]   m_araddr,
  output logic [7:0]          m_arlen,
  input  logic                m_rvalid,
  output logic                m_rready,
  input  logic [ID_W-1:0]     m_rid,
  input  logic [DATA_W-1:0]   m_rdata,
  input  logic                m_rlast,
  output logic                m_awvalid,
  input  logic                m_awready,
  output logic [ID_W-1:0]     m_awid,
  output logic [ADDR_W-1:0]   m_awaddr,
  output logic [7:0]          m_awlen,
  output logic                m_wvalid,
  input  logic                m_wready,
  output logic [DATA_W-1:0]   m_wdata,
  output logic [DATA_W/8-1:0] m_wstrb,
  output logic                m_wlast,
  input  logic                m_bvalid,
  output logic                m_bready,
  input  logic [ID_W-1:0]     m_bid,
  input  logic [1:0]          m_bresp
);

  localparam int STRB_W = DATA_W / 8;
  localparam int AR_W   = ID_W + ADDR_W + 8;
  localparam int AW_W   = ID_W + ADDR_W + 8;
  localparam int W_W    = DATA_W + STRB_W + 1;
  localparam int R_W    = ID_W + DATA_W + 1;
  localparam int B_W    = ID_W + 2;

  if (BYPASS) begin : g_bypass
    assign m_arvalid = s_arvalid;
    assign s_arready = m_arready;
    assign m_arid    = s_arid;
    assign m_araddr  = s_araddr;
    assign m_arlen   = s_arlen;

    assign s_rvalid  = m_rvalid;
    assign m_rready  = s_rready;
    assign s_rid     = m_rid;
    assign s_rdata   = m_rdata;
    assign s_rlast   = m_rlast;

    assign m_awvalid = s_awvalid;
    assign s_awready = m_awready;
    assign m_awid    = s_awid;
    assign m_awaddr  = s_awaddr;
    assign m_awlen   = s_awlen;

    assign m_wvalid  = s_wvalid;
    assign s_wready  = m_wready;
    assign m_wdata   = s_wdata;
    assign m_wstrb   = s_wstrb;
    assign m_wlast   = s_wlast;

    assign s_bvalid  = m_bvalid;
    assign m_bready  = s_bready;
    assign s_bid     = m_bid;
    assign s_bresp   = m_bresp;

    logic unused_bypass;
    assign unused_bypass = &{1'b0, s_clk, s_rst_n, m_clk, m_rst_n};
  end else begin : g_async
    // AR channel: s_clk -> m_clk
    logic [AR_W-1:0] ar_in_pay, ar_out_pay;
    assign ar_in_pay = {s_arid, s_araddr, s_arlen};
    assign {m_arid, m_araddr, m_arlen} = ar_out_pay;

    ttg_async_fifo #(
      .WIDTH       (AR_W),
      .DEPTH       (FIFO_DEPTH),
      .SYNC_STAGES (SYNC_STAGES)
    ) u_ar_fifo (
      .wr_clk   (s_clk),
      .wr_rst_n (s_rst_n),
      .wr_valid (s_arvalid),
      .wr_ready (s_arready),
      .wr_data  (ar_in_pay),
      .rd_clk   (m_clk),
      .rd_rst_n (m_rst_n),
      .rd_valid (m_arvalid),
      .rd_ready (m_arready),
      .rd_data  (ar_out_pay)
    );

    // AW channel: s_clk -> m_clk
    logic [AW_W-1:0] aw_in_pay, aw_out_pay;
    assign aw_in_pay = {s_awid, s_awaddr, s_awlen};
    assign {m_awid, m_awaddr, m_awlen} = aw_out_pay;

    ttg_async_fifo #(
      .WIDTH       (AW_W),
      .DEPTH       (FIFO_DEPTH),
      .SYNC_STAGES (SYNC_STAGES)
    ) u_aw_fifo (
      .wr_clk   (s_clk),
      .wr_rst_n (s_rst_n),
      .wr_valid (s_awvalid),
      .wr_ready (s_awready),
      .wr_data  (aw_in_pay),
      .rd_clk   (m_clk),
      .rd_rst_n (m_rst_n),
      .rd_valid (m_awvalid),
      .rd_ready (m_awready),
      .rd_data  (aw_out_pay)
    );

    // W channel: s_clk -> m_clk
    logic [W_W-1:0] w_in_pay, w_out_pay;
    assign w_in_pay = {s_wdata, s_wstrb, s_wlast};
    assign {m_wdata, m_wstrb, m_wlast} = w_out_pay;

    ttg_async_fifo #(
      .WIDTH       (W_W),
      .DEPTH       (FIFO_DEPTH),
      .SYNC_STAGES (SYNC_STAGES)
    ) u_w_fifo (
      .wr_clk   (s_clk),
      .wr_rst_n (s_rst_n),
      .wr_valid (s_wvalid),
      .wr_ready (s_wready),
      .wr_data  (w_in_pay),
      .rd_clk   (m_clk),
      .rd_rst_n (m_rst_n),
      .rd_valid (m_wvalid),
      .rd_ready (m_wready),
      .rd_data  (w_out_pay)
    );

    // R channel: m_clk -> s_clk
    logic [R_W-1:0] r_in_pay, r_out_pay;
    assign r_in_pay = {m_rid, m_rdata, m_rlast};
    assign {s_rid, s_rdata, s_rlast} = r_out_pay;

    ttg_async_fifo #(
      .WIDTH       (R_W),
      .DEPTH       (FIFO_DEPTH),
      .SYNC_STAGES (SYNC_STAGES)
    ) u_r_fifo (
      .wr_clk   (m_clk),
      .wr_rst_n (m_rst_n),
      .wr_valid (m_rvalid),
      .wr_ready (m_rready),
      .wr_data  (r_in_pay),
      .rd_clk   (s_clk),
      .rd_rst_n (s_rst_n),
      .rd_valid (s_rvalid),
      .rd_ready (s_rready),
      .rd_data  (r_out_pay)
    );

    // B channel: m_clk -> s_clk
    logic [B_W-1:0] b_in_pay, b_out_pay;
    assign b_in_pay = {m_bid, m_bresp};
    assign {s_bid, s_bresp} = b_out_pay;

    ttg_async_fifo #(
      .WIDTH       (B_W),
      .DEPTH       (FIFO_DEPTH),
      .SYNC_STAGES (SYNC_STAGES)
    ) u_b_fifo (
      .wr_clk   (m_clk),
      .wr_rst_n (m_rst_n),
      .wr_valid (m_bvalid),
      .wr_ready (m_bready),
      .wr_data  (b_in_pay),
      .rd_clk   (s_clk),
      .rd_rst_n (s_rst_n),
      .rd_valid (s_bvalid),
      .rd_ready (s_bready),
      .rd_data  (b_out_pay)
    );
  end

endmodule
`default_nettype wire
