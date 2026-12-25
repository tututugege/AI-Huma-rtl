// Ref: docs/modules/chip_top.md  Tapeout-oriented AI-Huma SoC top level (Real Full-AXI4 fabric)
`default_nettype none

// Real tapeout-oriented SoC top level (true two-tier physical hierarchy):
//   u_crg + u_core_tile (EXT_MMIO_EN=1, clk_core) + u_l2_l3_cdc (BYPASS=!L3_ASYNC_EN)
//   + u_l3_subsys (L3_ASYNC_EN, clk_uncore) + u_l3_xbar_cdc + 2-tier Full-AXI4 soc_xbar
//   + Native AXI4 BootROM & 64 KiB SRAM + AXI4-to-Lite Bridge + CLINT + PLIC + UART16550A + SysCtrl.
// Exposes only realistic chip pins with complete ARM IHI 0022E AXI4 DDR master port (default DDR_DATA_W=64).
module chip_top import ttg_cfg_pkg::*; import soc_pkg::*; import ttg_sram_pkg::*; #(
  parameter int DDR_DATA_W   = 64,    // 64 (8-beat 64B line), 128 (4-beat), or 256 (2-beat)
  parameter int DDR_ID_W     = 7,
  parameter bit L3_ASYNC_EN  = 1'b0,  // 0: single clk_core 0-cycle bypass; 1: async clk_uncore L3 partition
  parameter int L3_CDC_DEPTH = 8
) (
  // Clocks, Reset, DFT, Boot straps
  input  logic                    clk_core,
  input  logic                    clk_uncore,
  input  logic                    clk_rtc,
  input  logic                    por_rst_n,
  input  logic                    rst_uncore_n,
  input  logic                    dft_test_mode,
  input  logic                    dft_scan_en,
  input  logic [1:0]              boot_mode,
  // Real serial UART16550A pins
  input  logic                    uart_rxd,
  output logic                    uart_txd,
  // External IRQ pins (PLIC sources 2..8; source 1 is internal UART)
  input  logic [PLIC_NUM_SRC-2:0] ext_irq,
  // Complete ARM IHI 0022E Standard AXI4 External DDR Master port (timing-isolated via soc_axi_reg_slice)
  output logic                    ddr_arvalid,
  input  logic                    ddr_arready,
  output logic [DDR_ID_W-1:0]     ddr_arid,
  output logic [PA_BITS-1:0]      ddr_araddr,
  output logic [7:0]              ddr_arlen,
  output logic [2:0]              ddr_arsize,
  output logic [1:0]              ddr_arburst,
  output logic                    ddr_arlock,
  output logic [3:0]              ddr_arcache,
  output logic [2:0]              ddr_arprot,
  output logic [3:0]              ddr_arqos,
  output logic [3:0]              ddr_arregion,
  input  logic                    ddr_rvalid,
  output logic                    ddr_rready,
  input  logic [DDR_ID_W-1:0]     ddr_rid,
  input  logic [DDR_DATA_W-1:0]   ddr_rdata,
  input  logic [1:0]              ddr_rresp,
  input  logic                    ddr_rlast,
  output logic                    ddr_awvalid,
  input  logic                    ddr_awready,
  output logic [DDR_ID_W-1:0]     ddr_awid,
  output logic [PA_BITS-1:0]      ddr_awaddr,
  output logic [7:0]              ddr_awlen,
  output logic [2:0]              ddr_awsize,
  output logic [1:0]              ddr_awburst,
  output logic                    ddr_awlock,
  output logic [3:0]              ddr_awcache,
  output logic [2:0]              ddr_awprot,
  output logic [3:0]              ddr_awqos,
  output logic [3:0]              ddr_awregion,
  output logic                    ddr_wvalid,
  input  logic                    ddr_wready,
  output logic [DDR_DATA_W-1:0]   ddr_wdata,
  output logic [DDR_DATA_W/8-1:0] ddr_wstrb,
  output logic                    ddr_wlast,
  input  logic                    ddr_bvalid,
  output logic                    ddr_bready,
  input  logic [DDR_ID_W-1:0]     ddr_bid,
  input  logic [1:0]              ddr_bresp
);

  localparam int OC_ID_W = DDR_ID_W + 1;

  // ---- CRG ----
  // Joint reset contract (L3_ASYNC_EN=1): combine por_rst_n & rst_uncore_n into a single common
  // functional reset source feeding BOTH clk_core CRG (u_crg) and clk_uncore L3 reset sync
  // (u_l3_subsys), preventing unilateral hot-reset of only one side of the async CDC bridge.
  logic sys_rst_n, rtc_tick, sw_rst_req;
  logic joint_por_rst_n, raw_uncore_rst_n, l3_clk_int, l3_rst_n, l3_init_done;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  if (L3_ASYNC_EN) begin : g_uncore_async
    assign l3_clk_int       = clk_uncore;
    assign joint_por_rst_n  = dft_test_mode ? por_rst_n    : (por_rst_n & rst_uncore_n);
    assign raw_uncore_rst_n = dft_test_mode ? rst_uncore_n : (joint_por_rst_n & ~sw_rst_req);
  end else begin : g_uncore_sync
    assign l3_clk_int       = clk_core;
    assign joint_por_rst_n  = por_rst_n;
    assign raw_uncore_rst_n = sys_rst_n;
    logic unused_uncore_pins;
    assign unused_uncore_pins = &{1'b0, clk_uncore, rst_uncore_n};
  end

  soc_crg u_crg (
    .clk_core, .clk_rtc, .por_rst_n(joint_por_rst_n), .ext_ndmreset(1'b0), .sw_rst_req,
    .dft_test_mode, .dft_scan_en, .sys_rst_n, .rst_sw_addr, .rtc_tick
  );

  // ---- Interrupts & mtime from CLINT / PLIC ----
  logic clint_mtip, clint_msip, plic_meip, plic_seip, uart_irq;
  logic [63:0] clint_mtime;

`ifndef SYNTHESIS
  // Sim-only retirement wires from u_core_tile (stripped completely under SYNTHESIS; never chip pins)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [XLEN_BITS-1:0]     ftq_commit_info_resp_pc [COMMIT_WIDTH];
  logic [XLEN_BITS-1:0]     out_commit_entry_uop_diag_val [COMMIT_WIDTH];
  logic                     out_mispred, rob_bcast_exception, rob_bcast_fence, rob_bcast_fence_i;
  logic                     rob_bcast_flush, rob_bcast_mret, rob_bcast_sret;
  logic [XLEN_BITS-1:0]     out_redirect_pc, rob_bcast_pc;
  logic [COMMIT_WIDTH-1:0]  rob_commit_uop_br_taken, rob_commit_uop_dest_en;
  logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_inst;
  logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_load;
  logic [COMMIT_WIDTH-1:0]  rob_commit_uop_page_fault_store;
  logic [COMMIT_WIDTH-1:0]  rob_commit_uop_rob_flag, rob_commit_uop_stq_flag;
  logic [COMMIT_WIDTH-1:0]  rob_commit_valid;
  logic [5:0]               rob_commit_uop_dest_areg [COMMIT_WIDTH];
  logic [ROB_IDX_WIDTH-1:0] rob_commit_uop_rob_idx [COMMIT_WIDTH];
  logic [5:0]               rob_commit_uop_stq_idx [COMMIT_WIDTH];
  logic [4:0]               rob_commit_uop_type [COMMIT_WIDTH];
  logic                     env_rd_en;
  logic [PA_BITS-1:0]       env_rd_addr;
  logic [2:0]               env_rd_func3;
`ifdef RVFI
  logic [COMMIT_WIDTH-1:0]                rvfi_valid, rvfi_trap, rvfi_halt, rvfi_intr;
  logic [COMMIT_WIDTH*64-1:0]             rvfi_order;
  logic [COMMIT_WIDTH*32-1:0]             rvfi_insn;
  logic [COMMIT_WIDTH*2-1:0]              rvfi_mode, rvfi_ixl;
  logic [COMMIT_WIDTH*5-1:0]              rvfi_rs1_addr, rvfi_rs2_addr, rvfi_rd_addr;
  logic [COMMIT_WIDTH*(XLEN_BITS/8)-1:0]  rvfi_mem_rmask, rvfi_mem_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_rs1_rdata, rvfi_rs2_rdata, rvfi_rd_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_pc_rdata, rvfi_pc_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_mem_addr, rvfi_mem_rdata, rvfi_mem_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rmask, rvfi_csr_mstatus_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mstatus_rdata, rvfi_csr_mstatus_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rmask, rvfi_csr_misa_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_misa_rdata, rvfi_csr_misa_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rmask, rvfi_csr_medeleg_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_medeleg_rdata, rvfi_csr_medeleg_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rmask, rvfi_csr_mideleg_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mideleg_rdata, rvfi_csr_mideleg_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rmask, rvfi_csr_mie_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mie_rdata, rvfi_csr_mie_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rmask, rvfi_csr_mtvec_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtvec_rdata, rvfi_csr_mtvec_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rmask, rvfi_csr_mepc_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mepc_rdata, rvfi_csr_mepc_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rmask, rvfi_csr_mcause_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mcause_rdata, rvfi_csr_mcause_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rmask, rvfi_csr_mtval_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mtval_rdata, rvfi_csr_mtval_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rmask, rvfi_csr_mip_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_mip_rdata, rvfi_csr_mip_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rmask, rvfi_csr_stvec_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stvec_rdata, rvfi_csr_stvec_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rmask, rvfi_csr_sepc_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_sepc_rdata, rvfi_csr_sepc_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rmask, rvfi_csr_scause_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_scause_rdata, rvfi_csr_scause_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rmask, rvfi_csr_stval_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_stval_rdata, rvfi_csr_stval_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rmask, rvfi_csr_satp_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_satp_rdata, rvfi_csr_satp_wdata;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rmask, rvfi_csr_fcsr_wmask;
  logic [COMMIT_WIDTH*XLEN_BITS-1:0]      rvfi_csr_fcsr_rdata, rvfi_csr_fcsr_wdata;
`endif
  /* verilator lint_on UNUSEDSIGNAL */
`endif

  /* verilator lint_off UNUSEDSIGNAL */
  logic [63:0] sysctrl_core_ctl;
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- CoreTile L2 <-> u_l2_l3_cdc <-> u_l3_subsys <-> u_l3_xbar_cdc <-> u_xbar ----
  logic               l2_arvalid, l2_arready, l2_rvalid, l2_rready, l2_rlast;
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
  logic [7:0]         l3_up_awlen;
  logic [255:0]       l3_up_wdata;
  logic [31:0]        l3_up_wstrb;
  logic               l3_up_bvalid, l3_up_bready;
  logic [1:0]         l3_up_bresp;

  logic               m_arvalid, m_arready, m_rvalid, m_rready, m_awvalid, m_awready, m_wvalid, m_wready, m_wlast;
  logic               m_bvalid, m_bready, m_rlast;
  logic [5:0]         m_arid, m_rid, m_awid, m_bid;
  logic [PA_BITS-1:0] m_araddr, m_awaddr;
  logic [31:0]        m_wstrb;
  logic [7:0]         m_arlen, m_awlen;
  logic [255:0]       m_rdata, m_wdata;
  logic [1:0]         m_bresp;

  logic               c_arvalid, c_arready, c_rvalid, c_rready, c_awvalid, c_awready, c_wvalid, c_wready, c_wlast;
  logic               c_bvalid, c_bready;
  logic [5:0]         c_arid, c_rid, c_awid, c_bid;
  logic [PA_BITS-1:0] c_araddr, c_awaddr;
  logic [31:0]        c_wstrb;
  logic [7:0]         c_arlen, c_awlen;
  logic [255:0]       c_rdata, c_wdata;
  logic [1:0]         c_bresp;

  logic unused_l3_aux;
  assign unused_l3_aux = &{1'b0, l3_init_done, l2_rlast, m_rlast};

  logic               mmio_arvalid, mmio_arready, mmio_rvalid, mmio_rready, mmio_rlast, mmio_arlock, mmio_awlock;
  logic               mmio_awvalid, mmio_awready, mmio_wvalid, mmio_wready, mmio_wlast, mmio_bvalid, mmio_bready;
  logic [3:0]         mmio_arid, mmio_rid, mmio_awid, mmio_bid, mmio_arcache, mmio_awcache;
  logic [3:0]         mmio_arqos, mmio_awqos, mmio_arregion, mmio_awregion;
  logic [PA_BITS-1:0] mmio_araddr, mmio_awaddr;
  logic [7:0]   mmio_arlen, mmio_awlen, mmio_wstrb;
  logic [2:0]   mmio_arsize, mmio_awsize, mmio_arprot, mmio_awprot;
  logic [1:0]   mmio_arburst, mmio_awburst, mmio_rresp, mmio_bresp;
  logic [63:0]  mmio_rdata, mmio_wdata;

  // ---- Tier-1 Physical Partition A: CoreTile (pure clk_core) ----
  core_tile #(.EXT_MMIO_EN(1'b1)) u_core_tile (
    .clk(clk_core), .rst_n(sys_rst_n), .rst_sw_addr(rst_sw_addr),
    .dft_scan_en(dft_scan_en), .sram_cfg(DEFAULT_SRAM_CFG),
    .interrupt_inject_software_irq_pending(clint_msip),
    .interrupt_inject_software_irq_pending_valid(1'b1),
    .interrupt_inject_external_irq_pending(plic_meip),
    .interrupt_inject_external_irq_pending_valid(1'b1),
    .interrupt_inject_supervisor_external_irq_pending(plic_seip),
    .interrupt_inject_supervisor_external_irq_pending_valid(1'b1),
    .interrupt_inject_timer_irq_pending(clint_mtip),
    .interrupt_inject_timer_irq_pending_valid(1'b1),
    .clint_mtime(clint_mtime),
    .l2_arready, .l2_rvalid, .l2_rid, .l2_rdata,
    .l2_awready, .l2_wready, .l2_bvalid, .l2_bid, .l2_bresp,
    .l2_arvalid, .l2_arid, .l2_araddr, .l2_arlen, .l2_rready,
    .l2_awvalid, .l2_awid, .l2_awaddr, .l2_awlen,
    .l2_wvalid, .l2_wdata, .l2_wstrb, .l2_wlast, .l2_bready,
    .mmio_arready, .mmio_rvalid, .mmio_rlast, .mmio_awready, .mmio_wready, .mmio_bvalid,
    .mmio_rid, .mmio_bid, .mmio_rdata, .mmio_rresp, .mmio_bresp,
    .mmio_arvalid, .mmio_rready, .mmio_awvalid, .mmio_wvalid, .mmio_wlast, .mmio_bready,
    .mmio_arlock, .mmio_awlock, .mmio_arid, .mmio_awid, .mmio_arcache, .mmio_awcache,
    .mmio_arqos, .mmio_awqos, .mmio_arregion, .mmio_awregion, .mmio_araddr, .mmio_awaddr,
    .mmio_arlen, .mmio_awlen, .mmio_wstrb, .mmio_arsize, .mmio_awsize, .mmio_arprot, .mmio_awprot,
    .mmio_arburst, .mmio_awburst, .mmio_wdata
`ifndef SYNTHESIS
    ,
    .env_modeled(1'b0), .env_rdata(64'd0),
    .env_rd_en, .env_rd_addr, .env_rd_func3,
    .ftq_commit_info_resp_pc, .out_commit_entry_uop_diag_val, .out_mispred, .out_redirect_pc,
    .rob_bcast_exception, .rob_bcast_fence, .rob_bcast_fence_i, .rob_bcast_flush,
    .rob_bcast_mret, .rob_bcast_pc, .rob_bcast_sret,
    .rob_commit_uop_br_taken, .rob_commit_uop_dest_areg, .rob_commit_uop_dest_en,
    .rob_commit_uop_page_fault_inst, .rob_commit_uop_page_fault_load, .rob_commit_uop_page_fault_store,
    .rob_commit_uop_rob_flag, .rob_commit_uop_rob_idx, .rob_commit_uop_stq_flag, .rob_commit_uop_stq_idx,
    .rob_commit_uop_type, .rob_commit_valid
`ifdef RVFI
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

  // ---- Upstream CoreTile L2 -> L3 CDC Bridge (0-cycle bypass when L3_ASYNC_EN=0) ----
  axi4_async_bridge #(
    .BYPASS      (!L3_ASYNC_EN),
    .ID_W        (6),
    .ADDR_W      (PA_BITS),
    .DATA_W      (256),
    .FIFO_DEPTH  (L3_CDC_DEPTH),
    .SYNC_STAGES (2)
  ) u_l2_l3_cdc (
    .s_clk     (clk_core),
    .s_rst_n   (sys_rst_n),
    .s_arvalid (l2_arvalid),
    .s_arready (l2_arready),
    .s_arid    (l2_arid),
    .s_araddr  (l2_araddr),
    .s_arlen   (l2_arlen),
    .s_rvalid  (l2_rvalid),
    .s_rready  (l2_rready),
    .s_rid     (l2_rid),
    .s_rdata   (l2_rdata),
    .s_rlast   (l2_rlast),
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
    .m_clk     (l3_clk_int),
    .m_rst_n   (l3_rst_n),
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

  // ---- Tier-1 Physical Partition B: Peer L3 Subsystem (clk_uncore when L3_ASYNC_EN=1) ----
  l3_subsys #(
    .L3_ASYNC_EN (L3_ASYNC_EN)
  ) u_l3_subsys (
    .clk            (l3_clk_int),
    .rst_n          (raw_uncore_rst_n),
    .dft_test_mode  (dft_test_mode),
    .dft_scan_en    (dft_scan_en),
    .rst_sw_addr    (rst_sw_addr),
    .sram_cfg       (DEFAULT_SRAM_CFG),
    .l3_rst_n_o     (l3_rst_n),
    .l3_init_done_o (l3_init_done),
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
    .d_arvalid      (m_arvalid),
    .d_arready      (m_arready),
    .d_arid         (m_arid),
    .d_araddr       (m_araddr),
    .d_arlen        (m_arlen),
    .d_rvalid       (m_rvalid),
    .d_rready       (m_rready),
    .d_rid          (m_rid),
    .d_rdata        (m_rdata),
    .d_awvalid      (m_awvalid),
    .d_awready      (m_awready),
    .d_awid         (m_awid),
    .d_awaddr       (m_awaddr),
    .d_awlen        (m_awlen),
    .d_wvalid       (m_wvalid),
    .d_wready       (m_wready),
    .d_wdata        (m_wdata),
    .d_wstrb        (m_wstrb),
    .d_wlast        (m_wlast),
    .d_bvalid       (m_bvalid),
    .d_bready       (m_bready),
    .d_bid          (m_bid),
    .d_bresp        (m_bresp)
  );

  // ---- Downstream L3 -> soc_xbar CDC Bridge (0-cycle bypass when L3_ASYNC_EN=0) ----
  axi4_async_bridge #(
    .BYPASS      (!L3_ASYNC_EN),
    .ID_W        (6),
    .ADDR_W      (PA_BITS),
    .DATA_W      (256),
    .FIFO_DEPTH  (L3_CDC_DEPTH),
    .SYNC_STAGES (2)
  ) u_l3_xbar_cdc (
    .s_clk     (l3_clk_int),
    .s_rst_n   (l3_rst_n),
    .s_arvalid (m_arvalid),
    .s_arready (m_arready),
    .s_arid    (m_arid),
    .s_araddr  (m_araddr),
    .s_arlen   (m_arlen),
    .s_rvalid  (m_rvalid),
    .s_rready  (m_rready),
    .s_rid     (m_rid),
    .s_rdata   (m_rdata),
    .s_rlast   (m_rlast),
    .s_awvalid (m_awvalid),
    .s_awready (m_awready),
    .s_awid    (m_awid),
    .s_awaddr  (m_awaddr),
    .s_awlen   (m_awlen),
    .s_wvalid  (m_wvalid),
    .s_wready  (m_wready),
    .s_wdata   (m_wdata),
    .s_wstrb   (m_wstrb),
    .s_wlast   (m_wlast),
    .s_bvalid  (m_bvalid),
    .s_bready  (m_bready),
    .s_bid     (m_bid),
    .s_bresp   (m_bresp),
    .m_clk     (clk_core),
    .m_rst_n   (sys_rst_n),
    .m_arvalid (c_arvalid),
    .m_arready (c_arready),
    .m_arid    (c_arid),
    .m_araddr  (c_araddr),
    .m_arlen   (c_arlen),
    .m_rvalid  (c_rvalid),
    .m_rready  (c_rready),
    .m_rid     (c_rid),
    .m_rdata   (c_rdata),
    .m_rlast   (1'b0),
    .m_awvalid (c_awvalid),
    .m_awready (c_awready),
    .m_awid    (c_awid),
    .m_awaddr  (c_awaddr),
    .m_awlen   (c_awlen),
    .m_wvalid  (c_wvalid),
    .m_wready  (c_wready),
    .m_wdata   (c_wdata),
    .m_wstrb   (c_wstrb),
    .m_wlast   (c_wlast),
    .m_bvalid  (c_bvalid),
    .m_bready  (c_bready),
    .m_bid     (c_bid),
    .m_bresp   (c_bresp)
  );

  // ---- On-chip Full-AXI4 memory slaves: 0=BootROM, 1=SRAM ----
  logic [1:0]         mem_arvalid, mem_arready, mem_rvalid, mem_rready, mem_rlast, mem_arlock, mem_awlock;
  logic [1:0]         mem_awvalid, mem_awready, mem_wvalid, mem_wready, mem_wlast, mem_bvalid, mem_bready;
  logic [OC_ID_W-1:0] mem_arid [2], mem_rid [2], mem_awid [2], mem_bid [2];
  logic [PA_BITS-1:0] mem_araddr [2], mem_awaddr [2];
  logic [7:0]         mem_arlen [2], mem_awlen [2], mem_wstrb [2];
  logic [2:0]         mem_arsize [2], mem_awsize [2], mem_arprot [2], mem_awprot [2];
  logic [1:0]         mem_arburst [2], mem_awburst [2], mem_rresp [2], mem_bresp [2];
  logic [3:0]         mem_arcache [2], mem_awcache [2], mem_arqos [2], mem_awqos [2];
  logic [3:0]         mem_arregion [2], mem_awregion [2];
  logic [63:0]        mem_rdata [2], mem_wdata [2];

  // ---- On-chip AXI4-Lite peripheral slaves: 0=CLINT, 1=PLIC, 2=UART, 3=SysCtrl ----
  logic [3:0]  p_arvalid, p_arready, p_rvalid, p_rready;
  logic [3:0]         p_awvalid, p_awready, p_wvalid, p_wready, p_bvalid, p_bready;
  logic [PA_BITS-1:0] p_araddr [4], p_awaddr [4];
  logic [63:0] p_rdata  [4], p_wdata  [4];
  logic [7:0]  p_wstrb  [4];
  logic [1:0]  p_rresp  [4], p_bresp  [4];

  soc_xbar #(.DDR_DATA_W(DDR_DATA_W), .DDR_ID_W(DDR_ID_W), .OC_ID_W(OC_ID_W)) u_xbar (
    .clk(clk_core), .rst_n(sys_rst_n),
    .c_arvalid, .c_arready, .c_arid, .c_araddr, .c_arlen,
    .c_rvalid, .c_rready, .c_rid, .c_rdata,
    .c_awvalid, .c_awready, .c_awid, .c_awaddr, .c_awlen,
    .c_wvalid, .c_wready, .c_wdata, .c_wstrb, .c_wlast,
    .c_bvalid, .c_bready, .c_bid, .c_bresp,
    .mmio_arvalid, .mmio_arready, .mmio_arid, .mmio_araddr, .mmio_arlen, .mmio_arsize, .mmio_arburst,
    .mmio_arlock, .mmio_arcache, .mmio_arprot, .mmio_arqos, .mmio_arregion,
    .mmio_rvalid, .mmio_rready, .mmio_rid, .mmio_rdata, .mmio_rresp, .mmio_rlast,
    .mmio_awvalid, .mmio_awready, .mmio_awid, .mmio_awaddr, .mmio_awlen, .mmio_awsize, .mmio_awburst,
    .mmio_awlock, .mmio_awcache, .mmio_awprot, .mmio_awqos, .mmio_awregion,
    .mmio_wvalid, .mmio_wready, .mmio_wdata, .mmio_wstrb, .mmio_wlast,
    .mmio_bvalid, .mmio_bready, .mmio_bid, .mmio_bresp,
    .ddr_arvalid, .ddr_arready, .ddr_arid, .ddr_araddr, .ddr_arlen, .ddr_arsize, .ddr_arburst,
    .ddr_arlock, .ddr_arcache, .ddr_arprot, .ddr_arqos, .ddr_arregion,
    .ddr_rvalid, .ddr_rready, .ddr_rid, .ddr_rdata, .ddr_rresp, .ddr_rlast,
    .ddr_awvalid, .ddr_awready, .ddr_awid, .ddr_awaddr, .ddr_awlen, .ddr_awsize, .ddr_awburst,
    .ddr_awlock, .ddr_awcache, .ddr_awprot, .ddr_awqos, .ddr_awregion,
    .ddr_wvalid, .ddr_wready, .ddr_wdata, .ddr_wstrb, .ddr_wlast,
    .ddr_bvalid, .ddr_bready, .ddr_bid, .ddr_bresp,
    .mem_arvalid, .mem_arready, .mem_arid, .mem_araddr, .mem_arlen, .mem_arsize, .mem_arburst,
    .mem_arlock, .mem_arcache, .mem_arprot, .mem_arqos, .mem_arregion,
    .mem_rvalid, .mem_rready, .mem_rid, .mem_rdata, .mem_rresp, .mem_rlast,
    .mem_awvalid, .mem_awready, .mem_awid, .mem_awaddr, .mem_awlen, .mem_awsize, .mem_awburst,
    .mem_awlock, .mem_awcache, .mem_awprot, .mem_awqos, .mem_awregion,
    .mem_wvalid, .mem_wready, .mem_wdata, .mem_wstrb, .mem_wlast,
    .mem_bvalid, .mem_bready, .mem_bid, .mem_bresp,
    .p_arvalid, .p_arready, .p_araddr, .p_rvalid, .p_rready, .p_rdata, .p_rresp,
    .p_awvalid, .p_awready, .p_awaddr, .p_wvalid, .p_wready, .p_wdata, .p_wstrb,
    .p_bvalid, .p_bready, .p_bresp
  );

  soc_bootrom #(.ID_W(OC_ID_W)) u_bootrom (
    .clk(clk_core), .rst_n(sys_rst_n),
    .s_arvalid(mem_arvalid[0]), .s_arready(mem_arready[0]), .s_arid(mem_arid[0]), .s_araddr(mem_araddr[0]),
    .s_arlen(mem_arlen[0]), .s_arsize(mem_arsize[0]), .s_arburst(mem_arburst[0]), .s_arlock(mem_arlock[0]),
    .s_arcache(mem_arcache[0]), .s_arprot(mem_arprot[0]), .s_arqos(mem_arqos[0]), .s_arregion(mem_arregion[0]),
    .s_rvalid(mem_rvalid[0]), .s_rready(mem_rready[0]), .s_rid(mem_rid[0]), .s_rdata(mem_rdata[0]),
    .s_rresp(mem_rresp[0]), .s_rlast(mem_rlast[0]),
    .s_awvalid(mem_awvalid[0]), .s_awready(mem_awready[0]), .s_awid(mem_awid[0]), .s_awaddr(mem_awaddr[0]),
    .s_awlen(mem_awlen[0]), .s_awsize(mem_awsize[0]), .s_awburst(mem_awburst[0]), .s_awlock(mem_awlock[0]),
    .s_awcache(mem_awcache[0]), .s_awprot(mem_awprot[0]), .s_awqos(mem_awqos[0]), .s_awregion(mem_awregion[0]),
    .s_wvalid(mem_wvalid[0]), .s_wready(mem_wready[0]), .s_wdata(mem_wdata[0]), .s_wstrb(mem_wstrb[0]),
    .s_wlast(mem_wlast[0]),
    .s_bvalid(mem_bvalid[0]), .s_bready(mem_bready[0]), .s_bid(mem_bid[0]), .s_bresp(mem_bresp[0])
  );

  soc_sram #(.ID_W(OC_ID_W)) u_sram (
    .clk(clk_core), .rst_n(sys_rst_n), .sram_cfg(DEFAULT_SRAM_CFG),
    .s_arvalid(mem_arvalid[1]), .s_arready(mem_arready[1]), .s_arid(mem_arid[1]), .s_araddr(mem_araddr[1]),
    .s_arlen(mem_arlen[1]), .s_arsize(mem_arsize[1]), .s_arburst(mem_arburst[1]), .s_arlock(mem_arlock[1]),
    .s_arcache(mem_arcache[1]), .s_arprot(mem_arprot[1]), .s_arqos(mem_arqos[1]), .s_arregion(mem_arregion[1]),
    .s_rvalid(mem_rvalid[1]), .s_rready(mem_rready[1]), .s_rid(mem_rid[1]), .s_rdata(mem_rdata[1]),
    .s_rresp(mem_rresp[1]), .s_rlast(mem_rlast[1]),
    .s_awvalid(mem_awvalid[1]), .s_awready(mem_awready[1]), .s_awid(mem_awid[1]), .s_awaddr(mem_awaddr[1]),
    .s_awlen(mem_awlen[1]), .s_awsize(mem_awsize[1]), .s_awburst(mem_awburst[1]), .s_awlock(mem_awlock[1]),
    .s_awcache(mem_awcache[1]), .s_awprot(mem_awprot[1]), .s_awqos(mem_awqos[1]), .s_awregion(mem_awregion[1]),
    .s_wvalid(mem_wvalid[1]), .s_wready(mem_wready[1]), .s_wdata(mem_wdata[1]), .s_wstrb(mem_wstrb[1]),
    .s_wlast(mem_wlast[1]),
    .s_bvalid(mem_bvalid[1]), .s_bready(mem_bready[1]), .s_bid(mem_bid[1]), .s_bresp(mem_bresp[1])
  );

  soc_clint u_clint (
    .clk(clk_core), .rst_n(sys_rst_n), .rtc_tick, .mtip(clint_mtip), .msip(clint_msip), .mtime_o(clint_mtime),
    .s_arvalid(p_arvalid[0]), .s_arready(p_arready[0]), .s_araddr(p_araddr[0]),
    .s_rvalid(p_rvalid[0]),   .s_rready(p_rready[0]),   .s_rdata(p_rdata[0]),   .s_rresp(p_rresp[0]),
    .s_awvalid(p_awvalid[0]), .s_awready(p_awready[0]), .s_awaddr(p_awaddr[0]),
    .s_wvalid(p_wvalid[0]),   .s_wready(p_wready[0]),   .s_wdata(p_wdata[0]),   .s_wstrb(p_wstrb[0]),
    .s_bvalid(p_bvalid[0]),   .s_bready(p_bready[0]),   .s_bresp(p_bresp[0])
  );

  soc_plic u_plic (
    .clk(clk_core), .rst_n(sys_rst_n), .irq_src({ext_irq, uart_irq}), .meip(plic_meip), .seip(plic_seip),
    .s_arvalid(p_arvalid[1]), .s_arready(p_arready[1]), .s_araddr(p_araddr[1]),
    .s_rvalid(p_rvalid[1]),   .s_rready(p_rready[1]),   .s_rdata(p_rdata[1]),   .s_rresp(p_rresp[1]),
    .s_awvalid(p_awvalid[1]), .s_awready(p_awready[1]), .s_awaddr(p_awaddr[1]),
    .s_wvalid(p_wvalid[1]),   .s_wready(p_wready[1]),   .s_wdata(p_wdata[1]),   .s_wstrb(p_wstrb[1]),
    .s_bvalid(p_bvalid[1]),   .s_bready(p_bready[1]),   .s_bresp(p_bresp[1])
  );

  soc_uart u_uart (
    .clk(clk_core), .rst_n(sys_rst_n), .uart_rxd, .uart_txd, .irq_out(uart_irq),
    .s_arvalid(p_arvalid[2]), .s_arready(p_arready[2]), .s_araddr(p_araddr[2]),
    .s_rvalid(p_rvalid[2]),   .s_rready(p_rready[2]),   .s_rdata(p_rdata[2]),   .s_rresp(p_rresp[2]),
    .s_awvalid(p_awvalid[2]), .s_awready(p_awready[2]), .s_awaddr(p_awaddr[2]),
    .s_wvalid(p_wvalid[2]),   .s_wready(p_wready[2]),   .s_wdata(p_wdata[2]),   .s_wstrb(p_wstrb[2]),
    .s_bvalid(p_bvalid[2]),   .s_bready(p_bready[2]),   .s_bresp(p_bresp[2])
  );

  soc_sysctrl u_sysctrl (
    .clk(clk_core), .rst_n(sys_rst_n), .boot_mode, .sw_rst_req, .core_ctl_out(sysctrl_core_ctl),
    .s_arvalid(p_arvalid[3]), .s_arready(p_arready[3]), .s_araddr(p_araddr[3]),
    .s_rvalid(p_rvalid[3]),   .s_rready(p_rready[3]),   .s_rdata(p_rdata[3]),   .s_rresp(p_rresp[3]),
    .s_awvalid(p_awvalid[3]), .s_awready(p_awready[3]), .s_awaddr(p_awaddr[3]),
    .s_wvalid(p_wvalid[3]),   .s_wready(p_wready[3]),   .s_wdata(p_wdata[3]),   .s_wstrb(p_wstrb[3]),
    .s_bvalid(p_bvalid[3]),   .s_bready(p_bready[3]),   .s_bresp(p_bresp[3])
  );

endmodule

`default_nettype wire
