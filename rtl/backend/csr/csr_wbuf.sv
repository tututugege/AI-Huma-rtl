// Ref: back-end/Exu/Csr.cpp  Csr::comb_csr_write (csr_we/csr_idx/csr_wdata/csr_wcmd staging registers)
`default_nettype none

// A CSR instruction latches its write request (and execute-time read value for atomic counter RMW)
// at execute; the register file is only written when ROB commits it.
module csr_wbuf
  import csr_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        exe_we,
  input  logic [11:0] exe_idx,
  input  logic [31:0] exe_wdata,
  input  logic [1:0]  exe_wcmd,
  input  logic [31:0] exe_old_val,     // execute-time CSR read value (for atomic Zicsr RMW on mcycle/mcycleh)
  input  logic        flush,           // trap / interrupt flush discards staged CSR write
  input  logic        commit,
  output logic [11:0] pending_idx,
  output logic        commit_fire,     // commit of a staged write this cycle
  output logic [31:0] commit_wdata,    // raw write/set/clear operand
  output logic [1:0]  commit_wcmd,     // func3[1:0]: WCMD_S / WCMD_C / direct write
  output logic [31:0] commit_old_val   // staged execute-time read value
);

  logic        we_q, we_d;
  logic [11:0] idx_q, idx_d;
  logic [31:0] wdata_q, wdata_d;
  logic [1:0]  wcmd_q, wcmd_d;
  logic [31:0] old_q, old_d;

  assign pending_idx    = idx_q;
  assign commit_fire    = commit & we_q & ~flush;
  assign commit_wdata   = wdata_q;
  assign commit_wcmd    = wcmd_q;
  assign commit_old_val = old_q;

  always_comb begin
    idx_d   = exe_we ? exe_idx     : idx_q;
    wdata_d = exe_we ? exe_wdata   : wdata_q;
    wcmd_d  = exe_we ? exe_wcmd    : wcmd_q;
    old_d   = exe_we ? exe_old_val : old_q;
    // flush (trap/interrupt) or commit clears any staged write
    we_d    = (flush | commit_fire) ? 1'b0 : (exe_we | we_q);
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      we_q    <= 1'b0;
      idx_q   <= 12'd0;
      wdata_q <= 32'd0;
      wcmd_q  <= 2'd0;
      old_q   <= 32'd0;
    end else begin
      we_q    <= we_d;
      idx_q   <= idx_d;
      wdata_q <= wdata_d;
      wcmd_q  <= wcmd_d;
      old_q   <= old_d;
    end
  end

endmodule

`default_nettype wire
