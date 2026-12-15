`default_nettype none
// Ref: docs/modules/common.md section 4.1 (SRAM reset sweep & static tapeout configuration). RTL only;
// the trace-model starts with every table at its initial value. The SRAM wrappers (ttg_sram_1rw /
// ttg_sram_1r1w) hold no reset on their arrays: while their rst_n is low they write INIT_VAL to one
// address per cycle using the 4-state-safe sweep address `rst_sw_addr` broadcast from `ttg_rst_sweep`
// (eliminating unreset local counters and X-deadlock in GLS/4-state); after DEPTH cycles of reset every
// address 0..DEPTH-1 has been written exactly once. ttg_rst_sweep (soc_top, soc_crg) holds the reset of
// the whole design for SRAM_SWEEP_CYCLES cycles after the external reset is released, so every wrapper
// with DEPTH + 1 <= SRAM_SWEEP_CYCLES (checked at elaboration) is cleared.
package ttg_sram_pkg;
  // deepest swept wrapper: the LLC tables (axi_llc_pkg::SETS = 4096); +1 for margin, +3 spare
  // read by the SRAM wrappers and soc_top only: per-directory lint (lint.sh) compiles this package without them
  localparam int SRAM_SWEEP_CYCLES = 4100;
  localparam int SRAM_SWEEP_AW     = $clog2(SRAM_SWEEP_CYCLES);  // 13 bits: covers 0..4099 without wrap

  // Static SRAM read-margin / test configuration bus (tied to DEFAULT_SRAM_CFG at chip_top; never live RW MMIO)
  typedef struct packed {
    logic [3:0] rm;
    logic       rme;
    logic       test1;
  } sram_cfg_t;

  localparam sram_cfg_t DEFAULT_SRAM_CFG = '{rm: 4'b0010, rme: 1'b0, test1: 1'b0};
endpackage
`default_nettype wire
