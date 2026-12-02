// Ref: back-end/Exu/include/Fu.h  FuKind::I2F (operation class); arithmetic checked against SoftFloat.
// Synthesizable 2-stage pipelined RV64FD I2F core: fcvt.{s,d}.{w,wu,l,lu} and fmv.{w,d}.x.
// Latency = 2 cycles (accept at t, result valid at t+1, matching FP_I2F_LAT = 2).
// Bit-exact against Berkeley SoftFloat (verified by scripts/fp_synth_check.sh).
`default_nettype none
module fp_i2f_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic                 clk,
  input  logic [2:0]           func3,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]          imm,        // imm[11:5]=funct7, imm[4:0]=rs2
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0] int_src,
  input  logic [2:0]           frm,
  output logic [63:0]          result,
  output logic [4:0]           fflags,
  output logic                 illegal
);

  // Stage 0 (cycle t): decode, integer sign/magnitude, CLZ
  logic        is_d_d, is_d_q;
  logic [2:0]  rm_d, rm_q;
  logic        sign_d, sign_q;
  logic [63:0] data_d, data_q;
  logic [6:0]  lz_d, lz_q;
  logic        is_zero_d, is_zero_q;
  logic        is_fmv_d, is_fmv_q;
  logic        ill_d, ill_q;

  always_comb begin
    logic [6:0]  funct7;
    logic [4:0]  funct5, rs2;
    logic [1:0]  fmt;
    logic        is_long, is_signed;
    logic [63:0] val_ext, mag;

    funct7    = imm[11:5];
    rs2       = imm[4:0];
    fmt       = funct7[1:0];
    funct5    = funct7[6:2];
    is_d_d    = (fmt == 2'd1);
    rm_d      = fp_resolve_rm(func3, frm);

    is_long   = rs2[1];
    is_signed = !rs2[0];

    if (is_long) begin
      val_ext = int_src;
      sign_d  = is_signed && int_src[63];
    end else begin
      val_ext = is_signed ? {{32{int_src[31]}}, int_src[31:0]} : {32'd0, int_src[31:0]};
      sign_d  = is_signed && int_src[31];
    end

    mag       = sign_d ? (64'd0 - val_ext) : val_ext;
    is_zero_d = (mag == 64'd0);
    lz_d      = clz64(mag);

    is_fmv_d  = 1'b0;
    ill_d     = 1'b0;
    if (fmt > 2'd1) begin
      ill_d = 1'b1;
    end else if (funct5 == 5'h1e) begin
      // FMV.W.X / FMV.D.X
      is_fmv_d = 1'b1;
      if (rs2 != 5'd0 || func3 != 3'd0) ill_d = 1'b1;
    end else if (funct5 == 5'h1a) begin
      // FCVT.{S,D}.{W,WU,L,LU}
      if (rs2 > 5'd3 || !fp_rm_valid(rm_d)) ill_d = 1'b1;
    end else begin
      ill_d = 1'b1;
    end

    data_d = is_fmv_d ? int_src : mag;
  end

  always_ff @(posedge clk) begin
    is_d_q    <= is_d_d;
    rm_q      <= rm_d;
    sign_q    <= sign_d;
    data_q    <= data_d;
    lz_q      <= lz_d;
    is_zero_q <= is_zero_d;
    is_fmv_q  <= is_fmv_d;
    ill_q     <= ill_d;
  end

  // Stage 1 (cycle t+1): barrel shift, round, pack
  /* verilator lint_off UNUSEDSIGNAL */  // the top bit after normalisation is the implicit 1
  logic [63:0] norm;
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    norm    = data_q << lz_q[5:0];   // norm[63] = 1 when !is_zero_q
    result  = 64'd0;
    fflags  = 5'd0;
    illegal = ill_q;

    if (!ill_q) begin
      if (is_fmv_q) begin
        result = is_d_q ? data_q : fp_nanbox32(data_q[31:0]);
      end else if (is_zero_q) begin
        result = is_d_q ? 64'd0 : fp_nanbox32(32'd0);
      end else if (is_d_q) begin
        // Double: 52-bit mantissa = norm[62:11], g = norm[10], s = |norm[9:0]
        logic [10:0] exp_raw, exp_out;
        logic [52:0] mant_inc;
        logic        g, s, rinc;
        exp_raw        = 11'd1086 - {4'd0, lz_q};   // 1023 + (63 - lz)
        g              = norm[10];
        s              = |norm[9:0];
        rinc           = fp_round_inc(rm_q, sign_q, norm[11], g, s);
        mant_inc       = {1'b0, norm[62:11]} + {52'd0, rinc};
        exp_out        = exp_raw + {10'd0, mant_inc[52]};
        result         = {sign_q, exp_out, mant_inc[51:0]};
        fflags[FLG_NX] = g | s;
      end else begin
        // Single: 23-bit mantissa = norm[62:40], g = norm[39], s = |norm[38:0]
        logic [7:0]  exp_raw, exp_out;
        logic [23:0] mant_inc;
        logic        g, s, rinc;
        exp_raw        = 8'd190 - {1'b0, lz_q};     // 127 + (63 - lz)
        g              = norm[39];
        s              = |norm[38:0];
        rinc           = fp_round_inc(rm_q, sign_q, norm[40], g, s);
        mant_inc       = {1'b0, norm[62:40]} + {23'd0, rinc};
        exp_out        = exp_raw + {7'd0, mant_inc[23]};
        result         = fp_nanbox32({sign_q, exp_out, mant_inc[22:0]});
        fflags[FLG_NX] = g | s;
      end
    end
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
