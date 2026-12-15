// Ref: back-end/Exu/Csr.cpp  Csr::comb_exception (trap_pc)
`default_nettype none

// Trap vector (D15): vectored mode (tvec[0]) adds 4*code for interrupts; non-vectored / sync traps clear [1:0].
module csr_trap_target import ttg_cfg_pkg::*; (
  input  logic [XLEN_BITS-1:0] tvec,
  input  logic        is_interrupt,
  input  logic [3:0]  cause_code,
  output logic [XLEN_BITS-1:0] target_pc
);

  logic [XLEN_BITS-1:0] base_pc, vectored_pc;
  logic                 unused_tvec1;
  assign unused_tvec1 = tvec[1];
  assign base_pc      = {tvec[XLEN_BITS-1:2], 2'b00};
  assign vectored_pc  = base_pc + XLEN_BITS'({cause_code, 2'b00});
  assign target_pc    = (tvec[0] && is_interrupt) ? vectored_pc : base_pc;

endmodule

`default_nettype wire
