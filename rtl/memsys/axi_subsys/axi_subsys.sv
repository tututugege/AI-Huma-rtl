`default_nettype none
// Ref: AxiSubsystem.cpp + AXI_L2.cpp + AXI_L3.cpp (Phase 3: 1 MiB 4-bank 1RW L2 -> 16 MiB 4-slice 1RW L3 -> DDR)
// AXI memory hierarchy wrapper: connects the 4R/2W core masters to the 1 MiB 4-bank TRUE 6T 1RW
// Private L2 (l2_cache) and cascades its 256-bit AXI4 master into the 16 MiB 4-slice TRUE 6T 1RW
// Shared L3 (l3_cache), whose 256-bit AXI4 master drives DDR.
module axi_subsys import ttg_cfg_pkg::PA_BITS; import ttg_sram_pkg::SRAM_SWEEP_AW; (
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
  input  logic phase0,
  input  logic m_rd_valid [4],
  input  logic [PA_BITS-1:0] m_rd_addr [4],
  input  logic [7:0] m_rd_size [4],
  input  logic [3:0] m_rd_id [4],
  input  logic m_rd_bypass [4],
  input  logic m_rd_resp_ready [4],
  input  logic [11:0] m_rd_dcache_pc_hash,
  input  logic m_wr_valid [2],
  input  logic [PA_BITS-1:0] m_wr_addr [2],
  input  logic [511:0] m_wr_data [2],
  input  logic [63:0] m_wr_strb [2],
  input  logic [7:0] m_wr_size [2],
  input  logic [3:0] m_wr_id [2],
  input  logic m_wr_bypass [2],
  input  logic m_wr_resp_ready [2],
  input  logic d_arready,
  input  logic d_rvalid,
  input  logic [5:0] d_rid,
  input  logic [255:0] d_rdata,
  input  logic d_awready,
  input  logic d_wready,
  input  logic d_bvalid,
  input  logic [5:0] d_bid,
  input  logic [1:0] d_bresp,
  output logic m_rd_resp_valid [4],
  output logic [3:0] m_rd_resp_id [4],
  output logic [511:0] m_rd_resp_data [4],
  output logic m_rd_accepted [4],
  output logic m_rd_acc_new [4],
  output logic [3:0] m_rd_acc_new_id [4],
  output logic m_wr_acc_new [2],
  output logic [3:0] m_rd_accepted_id [4],
  output logic m_wr_accepted [2],
  output logic m_wr_resp_valid [2],
  output logic [3:0] m_wr_resp_id [2],
  output logic [1:0] m_wr_resp_resp [2],
  output logic d_rready,
  output logic d_bready,
  output logic m_rd0_req_ready,
  output logic m_rd3_req_ready,
  output logic m_wr1_req_ready,
  output logic d_arvalid,
  output logic [5:0] d_arid,
  output logic [PA_BITS-1:0] d_araddr,
  output logic [7:0] d_arlen,
  output logic d_awvalid,
  output logic [5:0] d_awid,
  output logic [PA_BITS-1:0] d_awaddr,
  output logic [7:0] d_awlen,
  output logic d_wvalid,
  output logic [255:0] d_wdata,
  output logic [31:0] d_wstrb,
  output logic d_wlast
);
  logic l2_rd_req_ready [4];
  logic l2_wr_req_ready [2];

  // L2 -> L3 256-bit AXI4 internal channel
  logic               l2_arvalid, l2_arready, l2_rvalid, l2_rready, l2_rlast;
  logic [5:0]         l2_arid, l2_rid;
  logic [PA_BITS-1:0] l2_araddr;
  logic [7:0]         l2_arlen;
  logic [255:0]       l2_rdata;
  logic               l2_awvalid, l2_awready, l2_wvalid, l2_wready, l2_wlast;
  logic [5:0]         l2_awid, l2_bid;
  logic [PA_BITS-1:0] l2_awaddr;
  logic [7:0]   l2_awlen;
  logic [255:0] l2_wdata;
  logic [31:0]  l2_wstrb;
  logic         l2_bvalid, l2_bready, l2_ext_pf_near_full;
  logic [1:0]   l2_bresp;

  l2_cache u_l2 (
    .clk, .rst_n, .rst_sw_addr,
    .sram_cfg        (ttg_sram_pkg::DEFAULT_SRAM_CFG),
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash,
    .ext_pf_valid    (1'b0),
    .ext_pf_line     ('0),
    .ext_pf_near_full(l2_ext_pf_near_full),
    .m_rd_req_ready  (l2_rd_req_ready),
    .m_rd_accepted, .m_rd_accepted_id, .m_rd_acc_new, .m_rd_acc_new_id,
    .m_rd_resp_valid, .m_rd_resp_id, .m_rd_resp_data,
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready  (l2_wr_req_ready),
    .m_wr_accepted, .m_wr_acc_new, .m_wr_resp_valid, .m_wr_resp_id, .m_wr_resp_resp,
    .d_arready       (l2_arready),
    .d_rvalid        (l2_rvalid),
    .d_rid           (l2_rid),
    .d_rdata         (l2_rdata),
    .d_awready       (l2_awready),
    .d_wready        (l2_wready),
    .d_bvalid        (l2_bvalid),
    .d_bid           (l2_bid),
    .d_bresp         (l2_bresp),
    .d_arvalid       (l2_arvalid),
    .d_arid          (l2_arid),
    .d_araddr        (l2_araddr),
    .d_arlen         (l2_arlen),
    .d_rready        (l2_rready),
    .d_awvalid       (l2_awvalid),
    .d_awid          (l2_awid),
    .d_awaddr        (l2_awaddr),
    .d_awlen         (l2_awlen),
    .d_wvalid        (l2_wvalid),
    .d_wdata         (l2_wdata),
    .d_wstrb         (l2_wstrb),
    .d_wlast         (l2_wlast),
    .d_bready        (l2_bready)
  );

  l3_cache u_l3 (
    .clk, .rst_n, .rst_sw_addr,
    .sram_cfg        (ttg_sram_pkg::DEFAULT_SRAM_CFG),
    .up_arvalid      (l2_arvalid),
    .up_arid         (l2_arid),
    .up_araddr       (l2_araddr),
    .up_arlen        (l2_arlen),
    .up_rready       (l2_rready),
    .up_awvalid      (l2_awvalid),
    .up_awid         (l2_awid),
    .up_awaddr       (l2_awaddr),
    .up_awlen        (l2_awlen),
    .up_wvalid       (l2_wvalid),
    .up_wdata        (l2_wdata),
    .up_wstrb        (l2_wstrb),
    .up_wlast        (l2_wlast),
    .up_bready       (l2_bready),
    .up_arready      (l2_arready),
    .up_rvalid       (l2_rvalid),
    .up_rid          (l2_rid),
    .up_rdata        (l2_rdata),
    .up_rlast        (l2_rlast),
    .up_awready      (l2_awready),
    .up_wready       (l2_wready),
    .up_bvalid       (l2_bvalid),
    .up_bid          (l2_bid),
    .up_bresp        (l2_bresp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata, .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_arvalid, .d_arid, .d_araddr, .d_arlen, .d_rready,
    .d_awvalid, .d_awid, .d_awaddr, .d_awlen,
    .d_wvalid, .d_wdata, .d_wstrb, .d_wlast, .d_bready
  );

  assign m_rd0_req_ready = l2_rd_req_ready[0];
  assign m_rd3_req_ready = l2_rd_req_ready[3];
  assign m_wr1_req_ready = l2_wr_req_ready[1];

  logic unused_ok;
  assign unused_ok = &{1'b0, phase0, l2_rlast, l2_ext_pf_near_full,
                       l2_rd_req_ready[1], l2_rd_req_ready[2], l2_wr_req_ready[0]};
endmodule

`default_nettype wire
