// Ref: back-end/include/config.h  FP / FPRF_NUM; F/D constants shared by the PRF, the execution units and the Exu
`default_nettype none
package fp_pkg;
  import ttg_cfg_pkg::*;

  localparam int FLEN = 64;                      // F/D register width
  localparam int FW = FLEN;                      // width of the FP data buses
  localparam int FFLAGS_W = 5;                   // NV DZ OF UF NX

  // rv64: flh (halfword) boxes upper 48 bits, flw (word) boxes upper 32 bits, fld returns full 64-bit word.
  function automatic logic [FW-1:0] fp_load_data(input logic [XLEN_BITS-1:0] d, input logic is_w, input logic is_h);
    return FW'({(is_w | is_h) ? 32'hFFFF_FFFF : d[63:32],
                is_h          ? 16'hFFFF      : d[31:16],
                d[15:0]});
  endfunction

  // model latency (cycles) of fdiv / fsqrt (S or D) from funct7: [1:0] = fmt (1 = D), [6:2] = funct5 (0x0b = fsqrt)
  localparam int FP_LAT_MAX = FP_FSQRT_D_LAT;
  localparam int FP_LAT_W = $clog2(FP_LAT_MAX);   // the iteration counter starts at latency - 1 <= FP_LAT_MAX - 1
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: funct7[1] (fmt high bit) is not part of the class
  function automatic int fp_div_latency(input logic [6:0] func7);
    logic d, sq;
    d  = func7[0];
    sq = (func7[6:2] == 5'h0b);
    if (sq) return d ? FP_FSQRT_D_LAT : FP_FSQRT_S_LAT;
    else    return d ? FP_FDIV_D_LAT : FP_FDIV_S_LAT;
  endfunction
  /* verilator lint_on UNUSEDSIGNAL */
endpackage
`default_nettype wire
