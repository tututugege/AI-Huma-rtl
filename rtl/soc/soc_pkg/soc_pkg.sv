// Ref: docs/modules/chip_top.md  AI-Huma SoC v1 address map, slave IDs, and IRQ map
`default_nettype none
/* verilator lint_off UNUSEDSIGNAL */
package soc_pkg;
  import ttg_cfg_pkg::PA_BITS;

  localparam int SOC_ADDR_W = PA_BITS;

  // ---- SoC slave IDs (decoded by soc_xbar) ----
  localparam int SLV_DDR     = 0;   // 0x0_8000_0000 .. (2^PA_BITS - 1) (62 GiB external DDR under PA36)
  localparam int SLV_BOOTROM = 1;   // 0x0000_0000 .. 0x0000_0FFF (4 KiB BootROM)
  localparam int SLV_CLINT   = 2;   // 0x0200_0000..0x0200_FFFF & 0x1FD0_E000..0x1FD0_EFFF
  localparam int SLV_PLIC    = 3;   // 0x0C00_0000 .. 0x0FFF_FFFF (64 MiB standard RISC-V PLIC)
  localparam int SLV_UART    = 4;   // 0x1000_0000 .. 0x1000_0FFF (NS16550A UART)
  localparam int SLV_SYSCTRL = 5;   // 0x1F00_0000 .. 0x1F00_0FFF (SysCtrl)
  localparam int SLV_SRAM    = 6;   // 0x3000_0000 .. 0x3000_FFFF (64 KiB On-Chip SRAM)
  localparam int SLV_ERR     = 7;   // unmapped -> DECERR (2'b11)

  // ---- Base addresses ----
  localparam logic [SOC_ADDR_W-1:0] ADDR_BOOTROM_BASE = SOC_ADDR_W'(32'h0000_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_CLINT_STD    = SOC_ADDR_W'(32'h0200_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_PLIC_BASE    = SOC_ADDR_W'(32'h0C00_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_UART_BASE    = SOC_ADDR_W'(32'h1000_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_SYSCTRL_BASE = SOC_ADDR_W'(32'h1F00_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_CLINT_DTS    = SOC_ADDR_W'(32'h1FD0_E000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_SRAM_BASE    = SOC_ADDR_W'(32'h3000_0000);
  localparam logic [SOC_ADDR_W-1:0] ADDR_DDR_BASE     = SOC_ADDR_W'(32'h8000_0000);

  // ---- PLIC IRQ assignments (1-indexed per RISC-V PLIC spec) ----
  localparam int PLIC_NUM_SRC = 8;

  // ---- Address decoder ----
  function automatic logic [2:0] soc_decode_slave(input logic [SOC_ADDR_W-1:0] addr);
    if (addr[SOC_ADDR_W-1:31] >= ADDR_DDR_BASE[SOC_ADDR_W-1:31])         return 3'(SLV_DDR);
    else if (addr[SOC_ADDR_W-1:12] == ADDR_BOOTROM_BASE[SOC_ADDR_W-1:12]) return 3'(SLV_BOOTROM);
    else if (addr[SOC_ADDR_W-1:16] == ADDR_CLINT_STD[SOC_ADDR_W-1:16])    return 3'(SLV_CLINT);
    else if (addr[SOC_ADDR_W-1:12] == ADDR_CLINT_DTS[SOC_ADDR_W-1:12])    return 3'(SLV_CLINT);
    else if (addr[SOC_ADDR_W-1:26] == ADDR_PLIC_BASE[SOC_ADDR_W-1:26])    return 3'(SLV_PLIC);
    else if (addr[SOC_ADDR_W-1:12] == ADDR_UART_BASE[SOC_ADDR_W-1:12])    return 3'(SLV_UART);
    else if (addr[SOC_ADDR_W-1:12] == ADDR_SYSCTRL_BASE[SOC_ADDR_W-1:12]) return 3'(SLV_SYSCTRL);
    else if (addr[SOC_ADDR_W-1:16] == ADDR_SRAM_BASE[SOC_ADDR_W-1:16])    return 3'(SLV_SRAM);
    else                                                                  return 3'(SLV_ERR);
  endfunction

endpackage
/* verilator lint_on UNUSEDSIGNAL */
`default_nettype wire
