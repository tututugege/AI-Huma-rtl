// Ref: rv_simu_mmu_v2.cpp SimCpu::cycle (u_core_tile + u_l2_l3_cdc + u_l3_subsys);
// DDR / MMIO / PhysMemory stay in the testbench (tb/core/core_tb).
`default_nettype none

module soc_top import ttg_cfg_pkg::*; import ttg_sram_pkg::*; #(
  parameter bit L3_ASYNC_EN  = 1'b0,
  parameter int L3_CDC_DEPTH = 8
) (
  input  logic clk,
  input  logic clk_cpu,
  input  logic rst_n,
  output logic init_done,   // stretched reset released (SRAM sweep done); the testbench counts cycles from here
  input  logic interrupt_inject_external_irq_pending,
  input  logic interrupt_inject_external_irq_pending_valid,
  input  logic interrupt_inject_supervisor_external_irq_pending,
  input  logic interrupt_inject_supervisor_external_irq_pending_valid,
  input  logic interrupt_inject_timer_irq_pending,
  input  logic interrupt_inject_timer_irq_pending_valid,
  input  logic [63:0] clint_mtime,
  output logic [XLEN_BITS-1:0] ftq_commit_info_resp_pc [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0] out_commit_entry_uop_diag_val [COMMIT_WIDTH],
  output logic out_mispred,
  output logic [XLEN_BITS-1:0] out_redirect_pc,
  output logic rob_bcast_exception,
  output logic rob_bcast_fence,
  output logic rob_bcast_fence_i,
  output logic rob_bcast_flush,
  output logic rob_bcast_mret,
  output logic [XLEN_BITS-1:0] rob_bcast_pc,
  output logic rob_bcast_sret,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_br_taken,
  output logic [5:0] rob_commit_uop_dest_areg [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_dest_en,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_inst,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_load,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_page_fault_store,
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_rob_flag,
  output logic [ROB_IDX_WIDTH-1:0] rob_commit_uop_rob_idx [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_uop_stq_flag,
  output logic [5:0] rob_commit_uop_stq_idx [COMMIT_WIDTH],
  output logic [4:0] rob_commit_uop_type [COMMIT_WIDTH],
  output logic [COMMIT_WIDTH-1:0] rob_commit_valid,
  input  logic env_modeled,
  input  logic [XLEN_BITS-1:0] env_rdata,
  output logic env_rd_en,
  output logic [PA_BITS-1:0] env_rd_addr,
  output logic [2:0] env_rd_func3,
  input  logic d_arready,
  input  logic d_rvalid,
  input  logic [5:0] d_rid,
  input  logic [255:0] d_rdata,
  input  logic d_awready,
  input  logic d_wready,
  input  logic d_bvalid,
  input  logic [5:0] d_bid,
  input  logic [1:0] d_bresp,
  output logic d_rready,
  output logic d_bready,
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
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  output logic [COMMIT_WIDTH-1:0]                rvfi_valid,
  output logic [COMMIT_WIDTH*64-1:0]             rvfi_order,
  output logic [COMMIT_WIDTH*32-1:0]             rvfi_insn,
  output logic [COMMIT_WIDTH-1:0]                rvfi_trap,
  output logic [COMMIT_WIDTH-1:0]                rvfi_halt,
  output logic [COMMIT_WIDTH-1:0]                rvfi_intr,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_mode,
  output logic [COMMIT_WIDTH*2-1:0]              rvfi_ixl,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs1_addr,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rs2_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs1_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs2_rdata,
  output logic [COMMIT_WIDTH*5-1:0]              rvfi_rd_addr,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rd_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_addr,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_rmask,
  output logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_wdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wmask,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rdata,
  output logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_wdata
`endif
`endif
);

  /* verilator lint_off UNUSEDSIGNAL */
  logic        unused_mmio_arvalid, unused_mmio_rready, unused_mmio_awvalid, unused_mmio_wvalid;
  logic        unused_mmio_wlast, unused_mmio_bready, unused_mmio_arlock, unused_mmio_awlock;
  logic [3:0]  unused_mmio_arid, unused_mmio_awid, unused_mmio_arcache, unused_mmio_awcache;
  logic [3:0]  unused_mmio_arqos, unused_mmio_awqos, unused_mmio_arregion, unused_mmio_awregion;
  logic [PA_BITS-1:0] unused_mmio_araddr, unused_mmio_awaddr;
  logic [7:0]  unused_mmio_arlen, unused_mmio_awlen, unused_mmio_wstrb;
  logic [2:0]  unused_mmio_arsize, unused_mmio_awsize, unused_mmio_arprot, unused_mmio_awprot;
  logic [1:0]  unused_mmio_arburst, unused_mmio_awburst;
  logic [63:0] unused_mmio_wdata;
  logic        unused_l3_init_done, unused_l2_rlast, unused_clk_cpu;
  /* verilator lint_on UNUSEDSIGNAL */
  assign unused_clk_cpu = clk_cpu;

  // Reset stretcher: every SRAM wrapper clears its array while reset is low (docs/modules/common.md 4.1)
  logic                     core_rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;
  ttg_rst_sweep u_rst_sweep (.clk, .rst_n_i(rst_n), .rst_n_o(core_rst_n), .sw_addr_o(rst_sw_addr), .init_done);

  // ---- CoreTile <-> CDC Bridge <-> Peer L3Subsys buses ----
  logic         l2_arvalid, l2_arready, l2_rvalid, l2_rready;
  logic [5:0]         l2_arid, l2_rid;
  logic [PA_BITS-1:0] l2_araddr;
  logic [7:0]         l2_arlen;
  logic [255:0]       l2_rdata;
  logic               l2_awvalid, l2_awready, l2_wvalid, l2_wready, l2_wlast;
  logic [5:0]         l2_awid, l2_bid;
  logic [PA_BITS-1:0] l2_awaddr;
  logic [7:0]         l2_awlen;
  logic [255:0]       l2_wdata;
  logic [31:0]        l2_wstrb;
  logic               l2_bvalid, l2_bready;
  logic [1:0]         l2_bresp;

  logic               l3_up_arvalid, l3_up_arready, l3_up_rvalid, l3_up_rready, l3_up_rlast;
  logic [5:0]         l3_up_arid, l3_up_rid;
  logic [PA_BITS-1:0] l3_up_araddr;
  logic [7:0]         l3_up_arlen;
  logic [255:0]       l3_up_rdata;
  logic               l3_up_awvalid, l3_up_awready, l3_up_wvalid, l3_up_wready, l3_up_wlast;
  logic [5:0]         l3_up_awid, l3_up_bid;
  logic [PA_BITS-1:0] l3_up_awaddr;
  logic [7:0]   l3_up_awlen;
  logic [255:0] l3_up_wdata;
  logic [31:0]  l3_up_wstrb;
  logic         l3_up_bvalid, l3_up_bready;
  logic [1:0]   l3_up_bresp;
  logic         l3_rst_n_int;

  core_tile #(.EXT_MMIO_EN(1'b0)) u_core_tile (
    .clk(clk),
    .rst_n(core_rst_n),
    .rst_sw_addr(rst_sw_addr),
    .dft_scan_en(1'b0),
    .sram_cfg(DEFAULT_SRAM_CFG),
    .interrupt_inject_software_irq_pending(1'b0),
    .interrupt_inject_software_irq_pending_valid(1'b0),
    .interrupt_inject_external_irq_pending,
    .interrupt_inject_external_irq_pending_valid,
    .interrupt_inject_supervisor_external_irq_pending,
    .interrupt_inject_supervisor_external_irq_pending_valid,
    .interrupt_inject_timer_irq_pending,
    .interrupt_inject_timer_irq_pending_valid,
    .clint_mtime,
    .l2_arready, .l2_rvalid, .l2_rid, .l2_rdata,
    .l2_awready, .l2_wready, .l2_bvalid, .l2_bid, .l2_bresp,
    .l2_arvalid, .l2_arid, .l2_araddr, .l2_arlen, .l2_rready,
    .l2_awvalid, .l2_awid, .l2_awaddr, .l2_awlen,
    .l2_wvalid, .l2_wdata, .l2_wstrb, .l2_wlast, .l2_bready,
    .mmio_arready(1'b0), .mmio_rvalid(1'b0), .mmio_rid(4'd0), .mmio_rdata(64'd0), .mmio_rresp(2'd0), .mmio_rlast(1'b0),
    .mmio_awready(1'b0), .mmio_wready(1'b0), .mmio_bvalid(1'b0), .mmio_bid(4'd0), .mmio_bresp(2'd0),
    .mmio_arvalid(unused_mmio_arvalid), .mmio_rready(unused_mmio_rready),
    .mmio_arid(unused_mmio_arid), .mmio_araddr(unused_mmio_araddr), .mmio_arlen(unused_mmio_arlen),
    .mmio_arsize(unused_mmio_arsize), .mmio_arburst(unused_mmio_arburst), .mmio_arlock(unused_mmio_arlock),
    .mmio_arcache(unused_mmio_arcache), .mmio_arprot(unused_mmio_arprot), .mmio_arqos(unused_mmio_arqos),
    .mmio_arregion(unused_mmio_arregion),
    .mmio_awvalid(unused_mmio_awvalid), .mmio_wvalid(unused_mmio_wvalid), .mmio_wlast(unused_mmio_wlast),
    .mmio_bready(unused_mmio_bready), .mmio_awid(unused_mmio_awid), .mmio_awaddr(unused_mmio_awaddr),
    .mmio_awlen(unused_mmio_awlen), .mmio_awsize(unused_mmio_awsize), .mmio_awburst(unused_mmio_awburst),
    .mmio_awlock(unused_mmio_awlock), .mmio_awcache(unused_mmio_awcache), .mmio_awprot(unused_mmio_awprot),
    .mmio_awqos(unused_mmio_awqos), .mmio_awregion(unused_mmio_awregion),
    .mmio_wdata(unused_mmio_wdata), .mmio_wstrb(unused_mmio_wstrb),
    .env_modeled, .env_rdata, .env_rd_en, .env_rd_addr, .env_rd_func3,
    .ftq_commit_info_resp_pc, .out_commit_entry_uop_diag_val, .out_mispred, .out_redirect_pc,
    .rob_bcast_exception, .rob_bcast_fence, .rob_bcast_fence_i, .rob_bcast_flush,
    .rob_bcast_mret, .rob_bcast_pc, .rob_bcast_sret,
    .rob_commit_uop_br_taken, .rob_commit_uop_dest_areg, .rob_commit_uop_dest_en,
    .rob_commit_uop_page_fault_inst, .rob_commit_uop_page_fault_load, .rob_commit_uop_page_fault_store,
    .rob_commit_uop_rob_flag, .rob_commit_uop_rob_idx, .rob_commit_uop_stq_flag, .rob_commit_uop_stq_idx,
    .rob_commit_uop_type, .rob_commit_valid
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_valid, .rvfi_order, .rvfi_insn, .rvfi_trap, .rvfi_halt, .rvfi_intr, .rvfi_mode, .rvfi_ixl,
    .rvfi_rs1_addr, .rvfi_rs2_addr, .rvfi_rs1_rdata, .rvfi_rs2_rdata, .rvfi_rd_addr, .rvfi_rd_wdata,
    .rvfi_pc_rdata, .rvfi_pc_wdata, .rvfi_mem_addr, .rvfi_mem_rmask, .rvfi_mem_wmask,
    .rvfi_mem_rdata, .rvfi_mem_wdata,
    .rvfi_csr_mstatus_rmask, .rvfi_csr_mstatus_wmask, .rvfi_csr_mstatus_rdata, .rvfi_csr_mstatus_wdata,
    .rvfi_csr_misa_rmask, .rvfi_csr_misa_wmask, .rvfi_csr_misa_rdata, .rvfi_csr_misa_wdata,
    .rvfi_csr_medeleg_rmask, .rvfi_csr_medeleg_wmask, .rvfi_csr_medeleg_rdata, .rvfi_csr_medeleg_wdata,
    .rvfi_csr_mideleg_rmask, .rvfi_csr_mideleg_wmask, .rvfi_csr_mideleg_rdata, .rvfi_csr_mideleg_wdata,
    .rvfi_csr_mie_rmask, .rvfi_csr_mie_wmask, .rvfi_csr_mie_rdata, .rvfi_csr_mie_wdata,
    .rvfi_csr_mtvec_rmask, .rvfi_csr_mtvec_wmask, .rvfi_csr_mtvec_rdata, .rvfi_csr_mtvec_wdata,
    .rvfi_csr_mepc_rmask, .rvfi_csr_mepc_wmask, .rvfi_csr_mepc_rdata, .rvfi_csr_mepc_wdata,
    .rvfi_csr_mcause_rmask, .rvfi_csr_mcause_wmask, .rvfi_csr_mcause_rdata, .rvfi_csr_mcause_wdata,
    .rvfi_csr_mtval_rmask, .rvfi_csr_mtval_wmask, .rvfi_csr_mtval_rdata, .rvfi_csr_mtval_wdata,
    .rvfi_csr_mip_rmask, .rvfi_csr_mip_wmask, .rvfi_csr_mip_rdata, .rvfi_csr_mip_wdata,
    .rvfi_csr_stvec_rmask, .rvfi_csr_stvec_wmask, .rvfi_csr_stvec_rdata, .rvfi_csr_stvec_wdata,
    .rvfi_csr_sepc_rmask, .rvfi_csr_sepc_wmask, .rvfi_csr_sepc_rdata, .rvfi_csr_sepc_wdata,
    .rvfi_csr_scause_rmask, .rvfi_csr_scause_wmask, .rvfi_csr_scause_rdata, .rvfi_csr_scause_wdata,
    .rvfi_csr_stval_rmask, .rvfi_csr_stval_wmask, .rvfi_csr_stval_rdata, .rvfi_csr_stval_wdata,
    .rvfi_csr_satp_rmask, .rvfi_csr_satp_wmask, .rvfi_csr_satp_rdata, .rvfi_csr_satp_wdata,
    .rvfi_csr_fcsr_rmask, .rvfi_csr_fcsr_wmask, .rvfi_csr_fcsr_rdata, .rvfi_csr_fcsr_wdata
`endif
`endif
  );

  axi4_async_bridge #(
    .BYPASS      (!L3_ASYNC_EN),
    .ID_W        (6),
    .ADDR_W      (PA_BITS),
    .DATA_W      (256),
    .FIFO_DEPTH  (L3_CDC_DEPTH),
    .SYNC_STAGES (2)
  ) u_l2_l3_cdc (
    .s_clk     (clk),
    .s_rst_n   (core_rst_n),
    .s_arvalid (l2_arvalid),
    .s_arready (l2_arready),
    .s_arid    (l2_arid),
    .s_araddr  (l2_araddr),
    .s_arlen   (l2_arlen),
    .s_rvalid  (l2_rvalid),
    .s_rready  (l2_rready),
    .s_rid     (l2_rid),
    .s_rdata   (l2_rdata),
    .s_rlast   (unused_l2_rlast),
    .s_awvalid (l2_awvalid),
    .s_awready (l2_awready),
    .s_awid    (l2_awid),
    .s_awaddr  (l2_awaddr),
    .s_awlen   (l2_awlen),
    .s_wvalid  (l2_wvalid),
    .s_wready  (l2_wready),
    .s_wdata   (l2_wdata),
    .s_wstrb   (l2_wstrb),
    .s_wlast   (l2_wlast),
    .s_bvalid  (l2_bvalid),
    .s_bready  (l2_bready),
    .s_bid     (l2_bid),
    .s_bresp   (l2_bresp),
    .m_clk     (clk),
    .m_rst_n   (l3_rst_n_int),
    .m_arvalid (l3_up_arvalid),
    .m_arready (l3_up_arready),
    .m_arid    (l3_up_arid),
    .m_araddr  (l3_up_araddr),
    .m_arlen   (l3_up_arlen),
    .m_rvalid  (l3_up_rvalid),
    .m_rready  (l3_up_rready),
    .m_rid     (l3_up_rid),
    .m_rdata   (l3_up_rdata),
    .m_rlast   (l3_up_rlast),
    .m_awvalid (l3_up_awvalid),
    .m_awready (l3_up_awready),
    .m_awid    (l3_up_awid),
    .m_awaddr  (l3_up_awaddr),
    .m_awlen   (l3_up_awlen),
    .m_wvalid  (l3_up_wvalid),
    .m_wready  (l3_up_wready),
    .m_wdata   (l3_up_wdata),
    .m_wstrb   (l3_up_wstrb),
    .m_wlast   (l3_up_wlast),
    .m_bvalid  (l3_up_bvalid),
    .m_bready  (l3_up_bready),
    .m_bid     (l3_up_bid),
    .m_bresp   (l3_up_bresp)
  );

  l3_subsys #(
    .L3_ASYNC_EN (L3_ASYNC_EN)
  ) u_l3_subsys (
    .clk            (clk),
    .rst_n          (core_rst_n),
    .dft_test_mode  (1'b0),
    .dft_scan_en    (1'b0),
    .rst_sw_addr    (rst_sw_addr),
    .sram_cfg       (DEFAULT_SRAM_CFG),
    .l3_rst_n_o     (l3_rst_n_int),
    .l3_init_done_o (unused_l3_init_done),
    .up_arvalid     (l3_up_arvalid),
    .up_arid        (l3_up_arid),
    .up_araddr      (l3_up_araddr),
    .up_arlen       (l3_up_arlen),
    .up_rready      (l3_up_rready),
    .up_awvalid     (l3_up_awvalid),
    .up_awid        (l3_up_awid),
    .up_awaddr      (l3_up_awaddr),
    .up_awlen       (l3_up_awlen),
    .up_wvalid      (l3_up_wvalid),
    .up_wdata       (l3_up_wdata),
    .up_wstrb       (l3_up_wstrb),
    .up_wlast       (l3_up_wlast),
    .up_bready      (l3_up_bready),
    .up_arready     (l3_up_arready),
    .up_rvalid      (l3_up_rvalid),
    .up_rid         (l3_up_rid),
    .up_rdata       (l3_up_rdata),
    .up_rlast       (l3_up_rlast),
    .up_awready     (l3_up_awready),
    .up_wready      (l3_up_wready),
    .up_bvalid      (l3_up_bvalid),
    .up_bid         (l3_up_bid),
    .up_bresp       (l3_up_bresp),
    .d_arready, .d_rvalid, .d_rid, .d_rdata, .d_awready, .d_wready, .d_bvalid, .d_bid, .d_bresp,
    .d_rready, .d_bready, .d_arvalid, .d_arid, .d_araddr, .d_arlen, .d_awvalid, .d_awid, .d_awaddr, .d_awlen,
    .d_wvalid, .d_wdata, .d_wstrb, .d_wlast
  );

endmodule
`default_nettype wire
