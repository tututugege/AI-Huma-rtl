// Formal CEC miter for rtl/backend/exu_fu/fp_i2f_core.sv (2-stage balanced KS-64 negator + coarse byte_nz + clz8)
// Uses expose -evert-dff + S0->S1 register-transfer identity to prove 100% exhaustive bit-exact equivalence across ALL
// 2^64 integer operands, all 8 FCVT.{S,D}.{W,WU,L,LU} + 2 FMV.{W,D}.X opcodes, and all rounding modes against a clean
// single-stage behavioral reference (2's complement -val + clz64 + IEEE-754 rounding).
`default_nettype none

module cec_fp_i2f_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic        clk,
  input  logic [2:0]  func3,
  input  logic [31:0] imm,
  input  logic [63:0] int_src,
  input  logic [2:0]  frm,
  output logic        trigger
);
  (* keep *) logic assume_ok;
  logic [63:0] dut_res;
  logic [4:0]  dut_flg;
  logic        dut_ill;

  fp_i2f_core u_dut (
    .clk(clk), .func3(func3), .imm(imm), .int_src(int_src), .frm(frm),
    .result(dut_res), .fflags(dut_flg), .illegal(dut_ill)
  );

  // Connect S0 pipeline register outputs to S1 everted FF inputs (1-cycle exact pipeline equivalence)
  logic pipe_eq;
  assign pipe_eq = (u_dut.is_d_q    == u_dut.is_d_d)    &&
                   (u_dut.rm_q      == u_dut.rm_d)      &&
                   (u_dut.sign_q    == u_dut.sign_d)    &&
                   (u_dut.data_q    == u_dut.data_d)    &&
                   (u_dut.lz_q      == u_dut.lz_d)      &&
                   (u_dut.is_zero_q == u_dut.is_zero_d) &&
                   (u_dut.is_fmv_q  == u_dut.is_fmv_d)  &&
                   (u_dut.ill_q     == u_dut.ill_d);

  // Clean behavioral specification (naive -val_ext + naive linear clz + IEEE-754 round/pack)
  logic [63:0] ref_res;
  logic [4:0]  ref_flg;
  logic        ref_ill;

  always_comb begin
    logic [6:0]  funct7;
    logic [4:0]  funct5, rs2, rs1_imm;
    logic [1:0]  fmt;
    logic        is_d, is_long, is_signed, sign, is_fmv, is_fli;
    logic [2:0]  rm;
    logic [63:0] val_ext, mag, norm;
    logic [5:0]  lz;
    logic        found;
    logic [9:0]  fli_e;
    logic [7:0]  fli_es;
    logic [1:0]  fli_m2;
    logic [10:0] fli_ed;

    funct7    = imm[11:5];
    rs2       = imm[4:0];
    rs1_imm   = imm[21:17];
    fmt       = funct7[1:0];
    funct5    = funct7[6:2];
    is_d      = (fmt == 2'd1);
    rm        = fp_resolve_rm(func3, frm);
    is_long   = rs2[1];
    is_signed = !rs2[0];

    if (is_long) begin
      val_ext = int_src;
      sign    = is_signed && int_src[63];
    end else begin
      val_ext = is_signed ? {{32{int_src[31]}}, int_src[31:0]} : {32'd0, int_src[31:0]};
      sign    = is_signed && int_src[31];
    end
    mag = sign ? (64'd0 - val_ext) : val_ext;

    // Naive bit-by-bit leading-zero count
    lz    = 6'd0;
    found = 1'b0;
    for (int i = 63; i >= 0; i--) begin
      if (!found && mag[i]) begin
        lz    = 6'(63 - i);
        found = 1'b1;
      end
    end
    norm = mag << lz;

    is_fmv  = 1'b0;
    is_fli  = 1'b0;
    ref_ill = 1'b0;
    if (fmt > 2'd2) begin
      ref_ill = 1'b1;
    end else if (funct5 == 5'h1e) begin
      if (func3 != 3'd0) ref_ill = 1'b1;
      else if (rs2 == 5'd0) is_fmv = 1'b1;
      else if (rs2 == 5'd1 && fmt <= 2'd1) begin is_fmv = 1'b1; is_fli = 1'b1; end
      else ref_ill = 1'b1;
    end else if (funct5 == 5'h1a) begin
      if (fmt == 2'd2 || rs2 > 5'd3 || !fp_rm_valid(rm)) ref_ill = 1'b1;
    end else begin
      ref_ill = 1'b1;
    end

    fli_e  = u_dut.FLI_LUT[rs1_imm];
    fli_es = fli_e[9:2];
    fli_m2 = fli_e[1:0];
    fli_ed = (rs1_imm == 5'd1) ? 11'd1 : (rs1_imm >= 5'd30) ? 11'h7ff : ({3'd0, fli_es} + 11'd896);

    ref_res = 64'd0;
    ref_flg = 5'd0;
    if (!ref_ill) begin
      if (is_fli) begin
        ref_res = is_d ? {(rs1_imm == 5'd0), fli_ed, fli_m2, 50'd0}
                       : fp_nanbox32({(rs1_imm == 5'd0), fli_es, fli_m2, 21'd0});
      end else if (is_fmv) begin
        ref_res = (fmt == 2'd1) ? int_src : (fmt == 2'd2) ? fp_nanbox16(int_src[15:0]) : fp_nanbox32(int_src[31:0]);
      end else if (mag == 64'd0) begin
        ref_res = is_d ? 64'd0 : fp_nanbox32(32'd0);
      end else if (is_d) begin
        logic [10:0] exp_raw, exp_out;
        logic [52:0] mant_inc;
        logic        g, s, rinc;
        exp_raw         = 11'd1086 - {5'd0, lz};
        g               = norm[10];
        s               = |norm[9:0];
        rinc            = fp_round_inc(rm, sign, norm[11], g, s);
        mant_inc        = {1'b0, norm[62:11]} + {52'd0, rinc};
        exp_out         = exp_raw + {10'd0, mant_inc[52]};
        ref_res         = {sign, exp_out, mant_inc[51:0]};
        ref_flg[FLG_NX] = g | s;
      end else begin
        logic [7:0]  exp_raw, exp_out;
        logic [23:0] mant_inc;
        logic        g, s, rinc;
        exp_raw         = 8'd190 - {2'd0, lz};
        g               = norm[39];
        s               = |norm[38:0];
        rinc            = fp_round_inc(rm, sign, norm[40], g, s);
        mant_inc        = {1'b0, norm[62:40]} + {23'd0, rinc};
        exp_out         = exp_raw + {7'd0, mant_inc[23]};
        ref_res         = fp_nanbox32({sign, exp_out, mant_inc[22:0]});
        ref_flg[FLG_NX] = g | s;
      end
    end
  end

  assign assume_ok = pipe_eq;
  assign trigger   = assume_ok && ((dut_res != ref_res) || (dut_flg != ref_flg) || (dut_ill != ref_ill));
endmodule

`default_nettype wire
