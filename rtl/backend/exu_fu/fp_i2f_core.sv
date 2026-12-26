// Ref: back-end/Exu/include/Fu.h  FuKind::I2F (operation class); arithmetic checked against SoftFloat.
// Synthesizable 2-stage pipelined RV64FD + Zfa + Zfhmin I2F core: fcvt.{s,d}.{w,wu,l,lu}, fmv.{w,d,h}.x, fli.{s,d}.
// Balanced 2-stage split (keeps FP_I2F_LAT = 2, targets < 0.85 ns on 12nm RVT+LVT):
//   S0: decode, sign-ext, explicit 64-bit Kogge-Stone negate for |val|, coarse 8-bit byte_nz[7:0],
//       plus pre-packed FMV.{W,D,H}.X / FLI.{S,D} (10-bit 32-entry LUT) straight into data_d.
//   S1: 3-bit coarse priority encode -> byte shift -> clz8 -> fine 0..7b shift -> round & pack (or pass data_q).
// Bit-exact against Berkeley SoftFloat / Spike (verified by scripts/fp_synth_check.sh).
`default_nettype none
module fp_i2f_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic                 clk,
  input  logic [2:0]           func3,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0]          imm,        // imm[21:17]=rs1(fli), imm[11:5]=funct7, imm[4:0]=rs2
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [XLEN_BITS-1:0] int_src,
  input  logic [2:0]           frm,
  output logic [63:0]          result,
  output logic [4:0]           fflags,
  output logic                 illegal
);

  // Compact 10-bit LUT for Zfa FLI.{S,D}: {exp_s[7:0], m2[1:0]} (sign = (idx == 0))
  localparam logic [9:0] FLI_LUT [32] = '{
    10'({8'd127, 2'b00}), 10'({8'd1,   2'b00}), 10'({8'd111, 2'b00}), 10'({8'd112, 2'b00}),
    10'({8'd119, 2'b00}), 10'({8'd120, 2'b00}), 10'({8'd123, 2'b00}), 10'({8'd124, 2'b00}),
    10'({8'd125, 2'b00}), 10'({8'd125, 2'b01}), 10'({8'd125, 2'b10}), 10'({8'd125, 2'b11}),
    10'({8'd126, 2'b00}), 10'({8'd126, 2'b01}), 10'({8'd126, 2'b10}), 10'({8'd126, 2'b11}),
    10'({8'd127, 2'b00}), 10'({8'd127, 2'b01}), 10'({8'd127, 2'b10}), 10'({8'd127, 2'b11}),
    10'({8'd128, 2'b00}), 10'({8'd128, 2'b01}), 10'({8'd128, 2'b10}), 10'({8'd129, 2'b00}),
    10'({8'd130, 2'b00}), 10'({8'd131, 2'b00}), 10'({8'd134, 2'b00}), 10'({8'd135, 2'b00}),
    10'({8'd142, 2'b00}), 10'({8'd143, 2'b00}), 10'({8'd255, 2'b00}), 10'({8'd255, 2'b10})
  };

  // Explicit 6-level 64-bit Kogge-Stone two's-complement negator (~x + 1)
  function automatic logic [63:0] ks_neg64(input logic [63:0] x);
    logic [63:0] g [7];
    logic [63:0] p [7];
    logic [63:0] inv;
    inv  = ~x;
    p[0] = inv;
    g[0] = {63'd0, inv[0]};
    for (int l = 0; l < 6; l++) begin
      for (int i = 0; i < 64; i++) begin
        if (i >= (1 << l)) begin
          g[l+1][i] = g[l][i] | (p[l][i] & g[l][i - (1 << l)]);
          p[l+1][i] = p[l][i] & p[l][i - (1 << l)];
        end else begin
          g[l+1][i] = g[l][i];
          p[l+1][i] = p[l][i];
        end
      end
    end
    return p[0] ^ {g[6][62:0], 1'b1};
  endfunction

  // Small 8-bit leading-zero count for fine shift inside Stage 1
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [2:0] clz8(input logic [7:0] x);
  /* verilator lint_on UNUSEDSIGNAL */
    if (x[7])      return 3'd0;
    else if (x[6]) return 3'd1;
    else if (x[5]) return 3'd2;
    else if (x[4]) return 3'd3;
    else if (x[3]) return 3'd4;
    else if (x[2]) return 3'd5;
    else if (x[1]) return 3'd6;
    else           return 3'd7;
  endfunction

  // =========================================================================
  // Stage 0 (cycle t): decode, integer sign/magnitude (KS64), coarse byte_nz
  // =========================================================================
  logic        is_d_d, is_d_q;
  logic [2:0]  rm_d, rm_q;
  logic        sign_d, sign_q;
  logic [63:0] data_d, data_q;
  /* verilator lint_off UNUSEDSIGNAL */  // byte_nz_q[0] implicit in priority encode fallback 3'd7
  logic [7:0]  byte_nz_d, byte_nz_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic        is_zero_d, is_zero_q;
  logic        is_fmv_d, is_fmv_q;
  logic        ill_d, ill_q;

  always_comb begin
    logic [6:0]  funct7;
    logic [4:0]  funct5, rs2, rs1_imm;
    logic [1:0]  fmt;
    logic        is_long, is_signed, fli_sgn;
    logic [9:0]  fli_entry;
    logic [7:0]  fli_exp_s;
    logic [1:0]  fli_m2;
    logic [10:0] fli_exp_d;
    logic [63:0] val_ext, mag, mag_neg, fmv_val, fli_val;

    funct7    = imm[11:5];
    rs2       = imm[4:0];
    rs1_imm   = imm[21:17];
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

    mag_neg = ks_neg64(val_ext);
    mag     = sign_d ? mag_neg : val_ext;

    for (int b = 0; b < 8; b++) begin
      byte_nz_d[b] = |mag[b*8 +: 8];
    end
    is_zero_d = ~(|byte_nz_d);

    // Pre-pack FMV.{W,D,H}.X and Zfa FLI.{S,D} into 64-bit NaN-boxed result in S0 (0 extra S1 logic!)
    fli_entry = FLI_LUT[rs1_imm];
    fli_exp_s = fli_entry[9:2];
    fli_m2    = fli_entry[1:0];
    fli_sgn   = (rs1_imm == 5'd0);
    fli_exp_d = (rs1_imm == 5'd1) ? 11'd1 : (rs1_imm >= 5'd30) ? 11'h7ff : ({3'd0, fli_exp_s} + 11'd896);
    fli_val   = is_d_d ? {fli_sgn, fli_exp_d, fli_m2, 50'd0}
                       : fp_nanbox32({fli_sgn, fli_exp_s, fli_m2, 21'd0});
    fmv_val   = (fmt == 2'd1) ? int_src
              : (fmt == 2'd2) ? fp_nanbox16(int_src[15:0])
                              : fp_nanbox32(int_src[31:0]);

    is_fmv_d  = 1'b0;
    ill_d     = 1'b0;
    if (fmt > 2'd2) begin
      ill_d = 1'b1;
    end else if (funct5 == 5'h1e) begin
      if (func3 != 3'd0) begin
        ill_d = 1'b1;
      end else if (rs2 == 5'd0) begin
        // FMV.W.X / FMV.D.X / FMV.H.X
        is_fmv_d = 1'b1;
      end else if (rs2 == 5'd1 && fmt <= 2'd1) begin
        // Zfa FLI.S / FLI.D (FLI.H is illegal without Zfh/Zvfh)
        is_fmv_d = 1'b1;
      end else begin
        ill_d = 1'b1;
      end
    end else if (funct5 == 5'h1a) begin
      // FCVT.{S,D}.{W,WU,L,LU} (Zfhmin has no FCVT.H.INT)
      if (fmt == 2'd2 || rs2 > 5'd3 || !fp_rm_valid(rm_d)) ill_d = 1'b1;
    end else begin
      ill_d = 1'b1;
    end

    data_d = is_fmv_d ? ((rs2 == 5'd1) ? fli_val : fmv_val) : mag;
  end

  always_ff @(posedge clk) begin
    is_d_q    <= is_d_d;
    rm_q      <= rm_d;
    sign_q    <= sign_d;
    data_q    <= data_d;
    byte_nz_q <= byte_nz_d;
    is_zero_q <= is_zero_d;
    is_fmv_q  <= is_fmv_d;
    ill_q     <= ill_d;
  end

  // =========================================================================
  // Stage 1 (cycle t+1): coarse byte shift, clz8, fine shift, round & pack
  // =========================================================================
  /* verilator lint_off UNUSEDSIGNAL */  // the top bit after normalisation is the implicit 1
  logic [63:0] norm;
  /* verilator lint_on UNUSEDSIGNAL */

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [2:0]  lz_hi, lz_lo;
    logic [5:0]  lz;
    logic [63:0] mag_coarse;

    if (byte_nz_q[7])      lz_hi = 3'd0;
    else if (byte_nz_q[6]) lz_hi = 3'd1;
    else if (byte_nz_q[5]) lz_hi = 3'd2;
    else if (byte_nz_q[4]) lz_hi = 3'd3;
    else if (byte_nz_q[3]) lz_hi = 3'd4;
    else if (byte_nz_q[2]) lz_hi = 3'd5;
    else if (byte_nz_q[1]) lz_hi = 3'd6;
    else                   lz_hi = 3'd7;

    unique case (lz_hi)
      3'd0: mag_coarse = data_q;
      3'd1: mag_coarse = {data_q[55:0],  8'd0};
      3'd2: mag_coarse = {data_q[47:0], 16'd0};
      3'd3: mag_coarse = {data_q[39:0], 24'd0};
      3'd4: mag_coarse = {data_q[31:0], 32'd0};
      3'd5: mag_coarse = {data_q[23:0], 40'd0};
      3'd6: mag_coarse = {data_q[15:0], 48'd0};
      3'd7: mag_coarse = {data_q[7:0],  56'd0};
    endcase

    lz_lo = clz8(mag_coarse[63:56]);
    lz    = {lz_hi, lz_lo};
    norm  = mag_coarse << lz_lo;     // norm[63] = 1 when !is_zero_q

    result  = 64'd0;
    fflags  = 5'd0;
    illegal = ill_q;

    if (!ill_q) begin
      if (is_fmv_q) begin
        result = data_q;
      end else if (is_zero_q) begin
        result = is_d_q ? 64'd0 : fp_nanbox32(32'd0);
      end else if (is_d_q) begin
        // Double: 52-bit mantissa = norm[62:11], g = norm[10], s = |norm[9:0]
        logic [10:0] exp_raw, exp_out;
        logic [52:0] mant_inc;
        logic        g, s, rinc;
        exp_raw        = 11'd1086 - {5'd0, lz};     // 1023 + (63 - lz)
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
        exp_raw        = 8'd190 - {2'd0, lz};       // 127 + (63 - lz)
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
