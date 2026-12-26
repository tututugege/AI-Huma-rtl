`default_nettype none
// Ref: docs/modules/l3_async_cdc.md  CoreTile-side L2 + 4R/2W AXI master port glue (clk_core domain)
// Encapsulates the clk_core-domain private L2 (l2_cache), CPU-side port adapter (axi_cpu_port_adapter),
// and ICache read response hold register (ic_resp_data_q), exposing a single 256-bit AXI4 master port
// at the clean physical CoreTile <-> L3Subsys boundary.
module core_tile_mem
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic clk,
  input  logic rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t                sram_cfg,
`endif
  // ICache read master (core side)
  input  logic mem_req_valid,
  input  logic [PA_BITS-1:0] mem_req_addr,
  input  logic [7:0] mem_req_total_size,
  input  logic mem_req_bypass,
  input  logic [3:0] mem_req_id,
  input  logic mem_resp_ready,
  output logic mem_req_ready,
  output logic mem_req_accepted,
  output logic [3:0] mem_req_accepted_id,
  output logic mem_resp_valid,
  output logic [3:0] mem_resp_id,
  output logic [31:0] mem_resp_data [ICACHE_WORD_NUM],
  // DCache MSHR read master / write buffer
  input  logic mshr_req_valid,
  input  logic [PA_BITS-1:0] mshr_req_addr,
  input  logic [3:0] mshr_req_id,
  input  logic [11:0] mshr_req_pc_hash,
  input  logic        ext_pf_valid,
  input  logic [PA_LINE_BITS-1:0] ext_pf_line,
  output logic        ext_pf_near_full,
  input  logic mshr_resp_ready,
  input  logic wb_req_valid,
  input  logic [PA_BITS-1:0] wb_req_addr,
  input  logic [31:0] wb_req_data [DCACHE_WORD_NUM],
  output logic mshr_req_accepted,
  output logic [3:0] mshr_req_accepted_id,
  output logic mshr_resp_valid,
  output logic [3:0] mshr_resp_id,
  output logic [31:0] mshr_resp_data [DCACHE_WORD_NUM],
  output logic wb_req_accepted,
  output logic wb_resp_valid,
  // PTW direct read master (MASTER_PTW_R = 2)
  input  logic ptw_axi_req_valid,
  input  logic [PA_BITS-1:0] ptw_axi_req_addr,
  input  logic [3:0] ptw_axi_req_id,
  input  logic ptw_axi_resp_ready,
  output logic ptw_axi_req_accepted,
  output logic ptw_axi_resp_valid,
  output logic [511:0] ptw_axi_resp_data,
  // Peripheral read / write masters
  input  logic pa_rd_valid,
  input  logic [PA_BITS-1:0] pa_rd_addr,
  input  logic [PA_SIZE_W-1:0] pa_rd_size,
  input  logic pa_rd_resp_ready,
  input  logic pa_wr_valid,
  input  logic [PA_BITS-1:0] pa_wr_addr,
  input  logic [PA_SIZE_W-1:0] pa_wr_size,
  input  logic [3:0] pa_wr_wstrb,
  input  logic [31:0] pa_wr_wdata,
  input  logic pa_wr_resp_ready,
  output logic pa_rd_accepted,
  output logic pa_rd_resp_valid,
  output logic [31:0] pa_rd_resp_data,
  output logic pa_wr_accepted,
  output logic pa_wr_resp_valid,
  // Downstream 256-bit AXI4 master port (to axi4_async_bridge -> l3_subsys)
  input  logic         l2_arready,
  input  logic         l2_rvalid,
  input  logic [5:0]   l2_rid,
  input  logic [255:0] l2_rdata,
  input  logic         l2_awready,
  input  logic         l2_wready,
  input  logic         l2_bvalid,
  input  logic [5:0]   l2_bid,
  input  logic [1:0]   l2_bresp,
  output logic               l2_arvalid,
  output logic [5:0]         l2_arid,
  output logic [PA_BITS-1:0] l2_araddr,
  output logic [7:0]         l2_arlen,
  output logic               l2_rready,
  output logic               l2_awvalid,
  output logic [5:0]         l2_awid,
  output logic [PA_BITS-1:0] l2_awaddr,
  output logic [7:0]   l2_awlen,
  output logic         l2_wvalid,
  output logic [255:0] l2_wdata,
  output logic [31:0]  l2_wstrb,
  output logic         l2_wlast,
  output logic         l2_bready
);

  logic [3:0]   ax_rd_accepted_id [4], ax_rd_resp_id [4];
  logic         ax_rd_accepted [4], ax_rd_resp_valid [4];
  logic [511:0] ax_rd_resp_data [4];
  logic         ax_wr_accepted [2], ax_wr_resp_valid [2];
  logic         ax_rd_acc_new [4], ax_wr_acc_new [2];
  logic [3:0]   ax_rd_acc_new_id [4];
  logic [3:0]   ax_wr_resp_id [2];
  logic [1:0]   ax_wr_resp_resp [2];
  logic         l2_rd_req_ready [4];
  logic         l2_wr_req_ready [2];
  logic         ad_ready [AX_NCH], ad_accepted [AX_NCH], ad_resp_valid [AX_NCH], ad_resp_ready [AX_NCH];
  logic [AX_ID_W-1:0] ad_accepted_id [AX_NCH], ad_resp_id [AX_NCH];
  logic         raw_ready [AX_NCH], raw_accepted [AX_NCH], raw_resp_valid [AX_NCH], raw_resp_ready [AX_NCH];
  logic [AX_ID_W-1:0] raw_accepted_id [AX_NCH], raw_resp_id [AX_NCH];

  for (genvar w = 0; w < DCACHE_WORD_NUM; w++) begin : g_mshr_data
    assign mshr_resp_data[w] = ax_rd_resp_data[1][32*w +: 32];
  end

  logic               m_rd_valid [4], m_rd_bypass [4], m_rd_resp_ready [4];
  logic [PA_BITS-1:0] m_rd_addr [4];
  logic [7:0]         m_rd_size [4];
  logic [3:0]         m_rd_id [4];
  logic               m_wr_valid [2], m_wr_bypass [2], m_wr_resp_ready [2];
  logic [PA_BITS-1:0] m_wr_addr [2];
  logic [511:0] m_wr_data [2];
  logic [63:0]  m_wr_strb [2];
  logic [7:0]   m_wr_size [2];
  logic [3:0]   m_wr_id [2];

  // Read master 0: ICache
  assign m_rd_valid[0]      = mem_req_valid;
  assign m_rd_addr[0]       = mem_req_addr;
  assign m_rd_size[0]       = mem_req_total_size;
  assign m_rd_id[0]         = mem_req_id;
  assign m_rd_bypass[0]     = mem_req_bypass;
  assign m_rd_resp_ready[0] = mem_resp_ready;
  // Read master 1: DCache MSHR (64B line fill)
  assign m_rd_valid[1]      = mshr_req_valid;
  assign m_rd_addr[1]       = mshr_req_addr;
  assign m_rd_size[1]       = 8'd63;
  assign m_rd_id[1]         = mshr_req_id;
  assign m_rd_bypass[1]     = 1'b0;
  assign m_rd_resp_ready[1] = mshr_resp_ready;
  // Read master 2: PTW direct read master (64B line)
  assign m_rd_valid[2]      = ptw_axi_req_valid;
  assign m_rd_addr[2]       = ptw_axi_req_addr;
  assign m_rd_size[2]       = 8'd63;
  assign m_rd_id[2]         = ptw_axi_req_id;
  assign m_rd_bypass[2]     = 1'b0;
  assign m_rd_resp_ready[2] = ptw_axi_resp_ready;
  // Read master 3: peripheral
  assign m_rd_valid[3]      = pa_rd_valid;
  assign m_rd_addr[3]       = pa_rd_addr;
  assign m_rd_size[3]       = 8'(pa_rd_size);
  assign m_rd_id[3]         = 4'd0;
  assign m_rd_bypass[3]     = 1'b1;
  assign m_rd_resp_ready[3] = pa_rd_resp_ready;
  // Write master 0: DCache write buffer
  assign m_wr_valid[0]      = wb_req_valid;
  assign m_wr_addr[0]       = wb_req_addr;
  for (genvar w = 0; w < DCACHE_WORD_NUM; w++) begin : g_wbdata
    assign m_wr_data[0][32*w +: 32] = wb_req_data[w];
  end
  assign m_wr_strb[0]       = '1;
  assign m_wr_size[0]       = 8'd63;
  assign m_wr_id[0]         = 4'd0;
  assign m_wr_bypass[0]     = 1'b0;
  assign m_wr_resp_ready[0] = 1'b1;
  // Write master 1: peripheral
  assign m_wr_valid[1]      = pa_wr_valid;
  assign m_wr_addr[1]       = pa_wr_addr;
  assign m_wr_data[1]       = 512'(pa_wr_wdata);
  assign m_wr_strb[1]       = 64'(pa_wr_wstrb);
  assign m_wr_size[1]       = 8'(pa_wr_size);
  assign m_wr_id[1]         = 4'd0;
  assign m_wr_bypass[1]     = 1'b1;
  assign m_wr_resp_ready[1] = pa_wr_resp_ready;

  l2_cache u_l2 (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .m_rd_valid, .m_rd_addr, .m_rd_size, .m_rd_id, .m_rd_bypass, .m_rd_resp_ready,
    .m_rd_dcache_pc_hash (mshr_req_pc_hash),
    .ext_pf_valid        (ext_pf_valid),
    .ext_pf_line         (ext_pf_line),
    .ext_pf_near_full    (ext_pf_near_full),
    .m_rd_req_ready      (l2_rd_req_ready),
    .m_rd_accepted       (ax_rd_accepted),
    .m_rd_accepted_id    (ax_rd_accepted_id),
    .m_rd_acc_new        (ax_rd_acc_new),
    .m_rd_acc_new_id     (ax_rd_acc_new_id),
    .m_rd_resp_valid     (ax_rd_resp_valid),
    .m_rd_resp_id        (ax_rd_resp_id),
    .m_rd_resp_data      (ax_rd_resp_data),
    .m_wr_valid, .m_wr_addr, .m_wr_data, .m_wr_strb, .m_wr_size, .m_wr_id, .m_wr_bypass, .m_wr_resp_ready,
    .m_wr_req_ready      (l2_wr_req_ready),
    .m_wr_accepted       (ax_wr_accepted),
    .m_wr_acc_new        (ax_wr_acc_new),
    .m_wr_resp_valid     (ax_wr_resp_valid),
    .m_wr_resp_id        (ax_wr_resp_id),
    .m_wr_resp_resp      (ax_wr_resp_resp),
    .d_arready           (l2_arready),
    .d_rvalid            (l2_rvalid),
    .d_rid               (l2_rid),
    .d_rdata             (l2_rdata),
    .d_awready           (l2_awready),
    .d_wready            (l2_wready),
    .d_bvalid            (l2_bvalid),
    .d_bid               (l2_bid),
    .d_bresp             (l2_bresp),
    .d_arvalid           (l2_arvalid),
    .d_arid              (l2_arid),
    .d_araddr            (l2_araddr),
    .d_arlen             (l2_arlen),
    .d_rready            (l2_rready),
    .d_awvalid           (l2_awvalid),
    .d_awid              (l2_awid),
    .d_awaddr            (l2_awaddr),
    .d_awlen             (l2_awlen),
    .d_wvalid            (l2_wvalid),
    .d_wdata             (l2_wdata),
    .d_wstrb             (l2_wstrb),
    .d_wlast             (l2_wlast),
    .d_bready            (l2_bready)
  );

  // ---- CPU views of the non-DCache masters ----
  assign raw_ready[0]       = l2_rd_req_ready[0];
  assign raw_ready[1]       = l2_rd_req_ready[3];
  assign raw_ready[2]       = l2_wr_req_ready[1];
  assign raw_accepted[0]    = ax_rd_accepted[0];
  assign raw_accepted[1]    = ax_rd_acc_new[3];
  assign raw_accepted[2]    = ax_wr_acc_new[1];
  assign raw_accepted_id[0] = ax_rd_accepted_id[0];
  assign raw_accepted_id[1] = ax_rd_acc_new_id[3];
  assign raw_accepted_id[2] = '0;
  assign raw_resp_valid[0]  = ax_rd_resp_valid[0];
  assign raw_resp_valid[1]  = ax_rd_resp_valid[3];
  assign raw_resp_valid[2]  = ax_wr_resp_valid[1];
  assign raw_resp_id[0]     = ax_rd_resp_id[0];
  assign raw_resp_id[1]     = ax_rd_resp_id[3];
  assign raw_resp_id[2]     = ax_wr_resp_id[1];
  assign raw_resp_ready[0]  = m_rd_resp_ready[0];
  assign raw_resp_ready[1]  = m_rd_resp_ready[3];
  assign raw_resp_ready[2]  = m_wr_resp_ready[1];

  axi_cpu_port_adapter u_adapt (
    .clk, .rst_n,
    .raw_ready, .raw_accepted, .raw_accepted_id, .raw_resp_valid, .raw_resp_id, .raw_resp_ready,
    .cpu_ready(ad_ready), .cpu_accepted(ad_accepted), .cpu_accepted_id(ad_accepted_id),
    .cpu_resp_valid(ad_resp_valid), .cpu_resp_id(ad_resp_id), .cpu_resp_ready(ad_resp_ready)
  );

  logic [511:0] ic_resp_data_q;
  logic [31:0]  pa_rd_resp_data_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ic_resp_data_q    <= 512'd0;
      pa_rd_resp_data_q <= 32'd0;
    end else begin
      if (raw_resp_valid[0] && !raw_resp_ready[0]) begin
        ic_resp_data_q <= ax_rd_resp_data[0];
      end
      if (raw_resp_valid[1] && !(raw_accepted[1] && (raw_resp_id[1] == raw_accepted_id[1]))) begin
        pa_rd_resp_data_q <= ax_rd_resp_data[3][31:0];
      end
    end
  end

  assign mem_req_ready       = ad_ready[0];
  assign mem_req_accepted    = ad_accepted[0];
  assign mem_req_accepted_id = ad_accepted_id[0];
  assign mem_resp_valid      = ad_resp_valid[0];
  assign mem_resp_id         = ad_resp_id[0];
  for (genvar w = 0; w < ICACHE_WORD_NUM; w++) begin : g_icdata
    assign mem_resp_data[w] = ic_resp_data_q[32*w +: 32];
  end

  assign mshr_req_accepted    = ax_rd_accepted[1];
  assign mshr_req_accepted_id = ax_rd_accepted_id[1];
  assign mshr_resp_valid      = ax_rd_resp_valid[1];
  assign mshr_resp_id         = ax_rd_resp_id[1];
  assign wb_req_accepted      = ax_wr_accepted[0];
  assign wb_resp_valid        = ax_wr_resp_valid[0];
  assign ptw_axi_req_accepted = ax_rd_accepted[2];
  assign ptw_axi_resp_valid   = ax_rd_resp_valid[2];
  assign ptw_axi_resp_data    = ax_rd_resp_data[2];
  assign pa_rd_accepted       = ad_accepted[1];
  assign pa_rd_resp_valid     = ad_resp_valid[1];
  assign pa_rd_resp_data      = pa_rd_resp_data_q;
  assign pa_wr_accepted       = ad_accepted[2];
  assign pa_wr_resp_valid     = ad_resp_valid[2];

  logic unused_ok;
  assign unused_ok = &{1'b0, ax_wr_resp_resp[0], ax_wr_resp_resp[1],
                       l2_rd_req_ready[1], l2_rd_req_ready[2], l2_wr_req_ready[0],
                       ad_resp_ready[0], ad_resp_ready[1], ad_resp_ready[2], ad_ready[1], ad_ready[2],
                       ad_accepted_id[1], ad_accepted_id[2], ad_resp_id[1], ad_resp_id[2],
                       ax_rd_accepted_id[2], ax_rd_resp_id[2],
                       ax_rd_acc_new[0], ax_rd_acc_new_id[0], ax_rd_acc_new[1], ax_rd_acc_new_id[1],
                       ax_rd_acc_new[2], ax_rd_acc_new_id[2], ax_wr_acc_new[0],
                       ax_rd_accepted[3], ax_rd_accepted_id[3], ax_wr_accepted[1]};

endmodule
`default_nettype wire
