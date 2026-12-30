// Ref: back-end/Exu/include/Fu.h  FuKind::FMISC (operation class); arithmetic checked against SoftFloat.
// Synthesizable 2-stage pipelined RV64FD + Zfa + Zfhmin FCVT core:
//   fcvt.s.d, fcvt.d.s, fcvt.{s,d}.h, fcvt.h.{s,d}, fround/froundnx.{s,d},
//   fcvt.{w,wu,l,lu}.{s,d}, fcvtmod.w.d.
// Latency = 2 cycles (accept at t, result valid at t+1, matching FP_MISC_LAT = 2).
// Bit-exact against Berkeley SoftFloat / Spike (verified by scripts/fp_synth_check.sh).
`default_nettype none
module fp_fcvt_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic        clk,
  input  logic [2:0]  func3,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] imm,          // imm[11:5]=funct7, imm[4:0]=rs2
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0] fsrc1,
  input  logic [2:0]  frm,
  output logic [63:0] result,
  output logic [4:0]  fflags,
  output logic        illegal
);

  typedef enum logic [2:0] {
    M_FAST     = 3'd0,
    M_NARROW_S = 3'd1,
    M_NARROW_H = 3'd2,
    M_ROUND    = 3'd3,
    M_F2I      = 3'd4,
    M_FCVTMOD  = 3'd5
  } fcvt_mode_e;

  // Compact 10-bit leading-zero count for Zfhmin f16 subnormal widening (fcvt.{s,d}.h)
  /* verilator lint_off UNUSEDSIGNAL */
  function automatic logic [3:0] clz10(input logic [9:0] x);
  /* verilator lint_on UNUSEDSIGNAL */
    if (x[9])      return 4'd0;
    else if (x[8]) return 4'd1;
    else if (x[7]) return 4'd2;
    else if (x[6]) return 4'd3;
    else if (x[5]) return 4'd4;
    else if (x[4]) return 4'd5;
    else if (x[3]) return 4'd6;
    else if (x[2]) return 4'd7;
    else if (x[1]) return 4'd8;
    else           return 4'd9;
  endfunction

  // =========================================================================
  // Stage 0 (cycle t): decode, exact widening / special cases, shifts & masks
  // =========================================================================
  fcvt_mode_e  s0_mode;
  logic        s0_ill, s0_sd_norm, s0_sign;
  logic        s0_is_long, s0_is_signed, s0_g, s0_s, s0_tiny_after, s0_sd_sub_hi;
  logic [2:0]  s0_rm;
  logic [63:0] s0_fast_res, s0_int_part, s0_clamp_max, s0_clamp_min;
  logic [4:0]  s0_fast_flg;
  logic [22:0] s0_sd_mant;
  logic [28:0] s0_sd_lo;
  logic signed [11:0] s0_sd_es;

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [6:0]  funct7;
    logic [4:0]  funct5, rs2;
    logic [1:0]  fmt;
    logic        is_d, is_h;
    logic [15:0] a16;
    logic [31:0] a32;
    // Shared right-shifter & thermometer-mask datapath for M_ROUND / M_FCVTMOD / M_F2I
    logic [52:0] sh_sig, sh_inc_oh;
    logic [51:0] sh_frac_mask, sh_sticky_mask, sh_g_oh;
    logic [5:0]  sh_rsh;
    logic [63:0] sh_int_rsh;
    logic        sh_lsb, sh_g, sh_s;

    funct7  = imm[11:5];
    rs2     = imm[4:0];
    fmt     = funct7[1:0];
    funct5  = funct7[6:2];
    is_d    = (fmt == 2'd1);
    is_h    = (fmt == 2'd2);
    s0_rm   = fp_resolve_rm(func3, frm);
    a16     = fp_unbox16(fsrc1);
    a32     = fp_unbox32(fsrc1);

    // Precompute shared 6-bit shift amount (1023 == 127 == -1 mod 64 -> 52 - e_unb == 51 - exp[5:0]),
    // 3-gate thermometer masks (ZERO 53-bit subtractors), and single shared 64-bit right shifter.
    sh_sig = is_d ? {1'b1, fsrc1[51:0]} : {1'b1, a32[22:0], 29'd0};
    sh_rsh = 6'd51 - (is_d ? fsrc1[57:52] : a32[28:23]);
    for (int b = 0; b < 53; b++) sh_inc_oh[b] = (sh_rsh == 6'(b));
    for (int b = 0; b < 52; b++) begin
      sh_frac_mask[b]   = (6'(b) < sh_rsh);
      sh_sticky_mask[b] = (6'(b + 1) < sh_rsh);
      sh_g_oh[b]        = (6'(b + 1) == sh_rsh);
    end
    sh_int_rsh = {11'd0, sh_sig} >> sh_rsh;
    sh_lsb     = |(sh_sig & sh_inc_oh);
    sh_g       = |(sh_sig[51:0] & sh_g_oh);
    sh_s       = |(sh_sig[51:0] & sh_sticky_mask);

    s0_mode       = M_FAST;
    s0_ill        = 1'b0;
    s0_sd_norm    = 1'b0;
    s0_sign       = 1'b0;
    s0_is_long    = 1'b0;
    s0_is_signed  = 1'b0;
    s0_g          = 1'b0;
    s0_s          = 1'b0;
    s0_tiny_after = 1'b0;
    s0_sd_sub_hi  = 1'b0;
    s0_fast_res   = 64'd0;
    s0_fast_flg   = 5'd0;
    s0_int_part   = 64'd0;
    s0_clamp_max  = 64'd0;
    s0_clamp_min  = 64'd0;
    s0_sd_mant    = 23'd0;
    s0_sd_lo      = 29'd0;
    s0_sd_es      = 12'sd0;

    if (fmt > 2'd2) begin
      s0_ill = 1'b1;
    end else if (funct5 == 5'h08) begin
      if (!fp_rm_valid(s0_rm)) begin
        s0_ill = 1'b1;
      end else if (is_h) begin
        // ---- Zfhmin FCVT.H.S (rs2=0) and FCVT.H.D (rs2=1) ----
        if (rs2 > 5'd1) begin
          s0_ill = 1'b1;
        end else begin
          logic        src_d, sa, is_exp_max, is_exp_zero;
          logic [51:0] ma52;
          logic signed [11:0] e_h;
          src_d       = rs2[0];
          sa          = src_d ? fsrc1[63] : a32[31];
          ma52        = src_d ? fsrc1[51:0] : {a32[22:0], 29'd0};
          is_exp_max  = src_d ? (&fsrc1[62:52]) : (&a32[30:23]);
          is_exp_zero = src_d ? (fsrc1[62:52] == 11'd0) : (a32[30:23] == 8'd0);
          e_h         = src_d ? ($signed({1'b0, fsrc1[62:52]}) - 12'sd1008)
                              : ($signed({4'd0, a32[30:23]}) - 12'sd112);
          if (is_exp_max) begin
            if (ma52 != 52'd0) begin
              s0_fast_res         = fp_nanbox16(CANON_NAN16);
              s0_fast_flg[FLG_NV] = !ma52[51];
            end else begin
              s0_fast_res = fp_nanbox16({sa, 5'h1f, 10'd0});
            end
          end else if (is_exp_zero && ma52 == 52'd0) begin
            s0_fast_res = fp_nanbox16({sa, 15'd0});
          end else begin
            logic st41;
            st41     = |ma52[40:0];
            s0_mode  = M_NARROW_H;
            s0_sign  = sa;
            s0_sd_es = e_h;
            if (e_h >= 12'sd1) begin
              s0_sd_norm = 1'b1;
              s0_sd_mant = {13'd0, ma52[51:42]};
              s0_g       = ma52[41];
              s0_s       = st41;
              s0_sd_lo   = 29'd0;
            end else begin
              logic [11:0] rsh;
              /* verilator lint_off UNUSEDSIGNAL */
              logic [13:0] sig14, sh14;
              /* verilator lint_on UNUSEDSIGNAL */
              logic        lost;
              s0_sd_norm = 1'b0;
              rsh        = 12'd1 - e_h;
              sig14      = {1'b1, ma52[51:41], st41, 1'b0};
              lost       = 1'b0;
              if (is_exp_zero || rsh >= 12'd13) begin
                sh14     = 14'd0;
                s0_g     = 1'b0;
                s0_s     = 1'b1;
                s0_sd_lo = 29'd0;
              end else begin
                sh14 = sig14 >> rsh[3:0];
                for (int b = 0; b < 13; b++) begin
                  if (b < int'(rsh[3:0])) lost = lost | sig14[b];
                end
                s0_g     = sh14[2];
                s0_s     = lost;
                s0_sd_lo = {sh14[1], 27'd0, sh14[0]};
              end
              s0_sd_mant    = {13'd0, sh14[12:3]};
              s0_sd_sub_hi  = (e_h == 12'sd0) && (&ma52[51:42]);
              s0_tiny_after = !s0_sd_sub_hi;
            end
          end
        end
      end else if (rs2 == 5'd2) begin
        // ---- Zfhmin FCVT.S.H (fmt=0, rs2=2) and FCVT.D.H (fmt=1, rs2=2): exact widening in S0 ----
        logic        sh;
        logic [4:0]  eh;
        logic [9:0]  mh;
        sh = a16[15];
        eh = a16[14:10];
        mh = a16[9:0];
        if (&eh) begin
          if (mh != 10'd0) begin
            s0_fast_res         = is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
            s0_fast_flg[FLG_NV] = !mh[9];
          end else begin
            s0_fast_res = is_d ? {sh, 11'h7ff, 52'd0} : fp_nanbox32({sh, 8'hff, 23'd0});
          end
        end else if (eh == 5'd0) begin
          if (mh == 10'd0) begin
            s0_fast_res = is_d ? {sh, 63'd0} : fp_nanbox32({sh, 31'd0});
          end else begin
            logic [3:0] lz;
            logic [9:0] norm10;
            lz     = clz10(mh);
            norm10 = mh << (lz + 4'd1);
            if (is_d) s0_fast_res = {sh, 11'd1008 - {7'd0, lz}, norm10, 42'd0};
            else      s0_fast_res = fp_nanbox32({sh, 8'd112 - {4'd0, lz}, norm10, 13'd0});
          end
        end else begin
          if (is_d) s0_fast_res = {sh, {6'd0, eh} + 11'd1008, mh, 42'd0};
          else      s0_fast_res = fp_nanbox32({sh, {3'd0, eh} + 8'd112, mh, 13'd0});
        end
      end else if (rs2 == 5'd4 || rs2 == 5'd5) begin
        // ---- Zfa FROUND.{S,D} (rs2=4) and FROUNDNX.{S,D} (rs2=5) ----
        logic        sa, is_nan, is_inf, is_zero, is_sub;
        logic [10:0] exp_in;
        logic [51:0] ma52;
        logic signed [11:0] e_unb;
        if (is_d) begin
          sa      = fsrc1[63];
          exp_in  = fsrc1[62:52];
          ma52    = fsrc1[51:0];
          is_nan  = (&exp_in) && (ma52 != 52'd0);
          is_inf  = (&exp_in) && (ma52 == 52'd0);
          is_zero = (exp_in == 11'd0) && (ma52 == 52'd0);
          is_sub  = (exp_in == 11'd0) && (ma52 != 52'd0);
          e_unb   = is_sub ? -12'sd1022 : ($signed({1'b0, exp_in}) - 12'sd1023);
        end else begin
          sa      = a32[31];
          exp_in  = {3'd0, a32[30:23]};
          ma52    = {a32[22:0], 29'd0};
          is_nan  = (&a32[30:23]) && (a32[22:0] != 23'd0);
          is_inf  = (&a32[30:23]) && (a32[22:0] == 23'd0);
          is_zero = (a32[30:0] == 31'd0);
          is_sub  = (a32[30:23] == 8'd0) && (a32[22:0] != 23'd0);
          e_unb   = is_sub ? -12'sd126 : ($signed({4'd0, a32[30:23]}) - 12'sd127);
        end

        if (is_nan) begin
          s0_fast_res         = is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
          s0_fast_flg[FLG_NV] = !ma52[51];
        end else if (is_inf || is_zero || e_unb >= (is_d ? 12'sd52 : 12'sd23)) begin
          s0_fast_res = is_d ? fsrc1 : fp_nanbox32(a32);
        end else begin
          s0_mode      = M_ROUND;
          s0_sign      = sa;
          s0_is_long   = is_d;       // 1 = D, 0 = S
          s0_is_signed = rs2[0];     // 1 = froundnx, 0 = fround
          if (e_unb < 12'sd0) begin
            s0_sd_norm = 1'b1;       // |x| < 1.0 -> rounds to +-0.0 or +-1.0
            s0_g       = (!is_sub) && (e_unb == -12'sd1);
            s0_s       = is_sub || (e_unb < -12'sd1) || (ma52 != 52'd0);
          end else begin
            s0_sd_norm   = 1'b0;
            s0_sd_sub_hi = sh_lsb;                                  // lsb of integral part
            s0_g         = sh_g;                                    // guard bit
            s0_s         = sh_s;                                    // sticky bits
            s0_int_part  = {1'b0, exp_in, ma52 & ~sh_frac_mask};
            s0_clamp_max = {11'd0, sh_inc_oh};
          end
        end
      end else if (is_d) begin
        // ---- FCVT.D.S (is_d=1, rs2=0) ----
        if (rs2 != 5'd0) begin
          s0_ill = 1'b1;
        end else begin
          logic        sa;
          logic [7:0]  ea;
          logic [22:0] ma;
          sa = a32[31];
          ea = a32[30:23];
          ma = a32[22:0];
          if (&ea) begin
            if (ma != 23'd0) begin
              s0_fast_res         = CANON_NAN64;
              s0_fast_flg[FLG_NV] = !ma[22];
            end else begin
              s0_fast_res = {sa, 11'h7ff, 52'd0};
            end
          end else if (ea == 8'd0) begin
            if (ma == 23'd0) begin
              s0_fast_res = {sa, 63'd0};
            end else begin
              logic [6:0]  lz;
              /* verilator lint_off UNUSEDSIGNAL */
              logic [63:0] norm;
              /* verilator lint_on UNUSEDSIGNAL */
              logic [10:0] ed;
              lz          = clz64({ma, 41'd0});
              norm        = {ma, 41'd0} << (lz[4:0] + 5'd1);
              ed          = 11'd896 - {4'd0, lz};
              s0_fast_res = {sa, ed, norm[63:12]};
            end
          end else begin
            s0_fast_res = {sa, {3'd0, ea} + 11'd896, ma, 29'd0};
          end
        end
      end else begin
        // ---- FCVT.S.D (is_d=0, rs2=1) ----
        if (rs2 != 5'd1) begin
          s0_ill = 1'b1;
        end else begin
          logic        sa;
          logic [10:0] ea;
          logic [51:0] ma;
          sa = fsrc1[63];
          ea = fsrc1[62:52];
          ma = fsrc1[51:0];
          if (&ea) begin
            if (ma != 52'd0) begin
              s0_fast_res         = fp_nanbox32(CANON_NAN32);
              s0_fast_flg[FLG_NV] = !ma[51];
            end else begin
              s0_fast_res = fp_nanbox32({sa, 8'hff, 23'd0});
            end
          end else if (ea == 11'd0 && ma == 52'd0) begin
            s0_fast_res = fp_nanbox32({sa, 31'd0});
          end else begin
            logic signed [11:0] e_s;
            s0_mode  = M_NARROW_S;
            s0_sign  = sa;
            e_s      = $signed({1'b0, ea}) - 12'sd896;
            s0_sd_es = e_s;
            if (e_s >= 12'sd1) begin
              s0_sd_norm = 1'b1;
              s0_sd_mant = ma[51:29];
              s0_g       = ma[28];
              s0_s       = |ma[27:0];
            end else begin
              logic [11:0] rsh;
              /* verilator lint_off UNUSEDSIGNAL */
              logic [53:0] sig54, shifted;
              /* verilator lint_on UNUSEDSIGNAL */
              logic        lost;
              s0_sd_norm = 1'b0;
              rsh        = 12'd1 - e_s;
              sig54      = {1'b1, ma, 1'b0};
              lost       = 1'b0;
              if (ea == 11'd0 || rsh >= 12'd26) begin
                shifted  = 54'd0;
                s0_g     = 1'b0;
                s0_s     = 1'b1;
                s0_sd_lo = 29'd0;
              end else begin
                shifted = sig54 >> rsh[4:0];
                for (int b = 0; b < 26; b++) begin
                  if (b < int'(rsh[4:0])) lost = lost | sig54[b];
                end
                s0_g     = shifted[29];
                s0_s     = lost;
                s0_sd_lo = shifted[28:0];
              end
              s0_sd_mant    = shifted[52:30];
              s0_sd_sub_hi  = (e_s == 12'sd0) && (&ma[51:29]);
              s0_tiny_after = !s0_sd_sub_hi;
            end
          end
        end
      end
    end else if (funct5 == 5'h18) begin
      // ---- FCVT.{W,WU,L,LU}.{S,D} + Zfa FCVTMOD.W.D (fmt=1, rs2=8, func3==1 static RTZ) ----
      if (is_h) begin
        s0_ill = 1'b1;
      end else if (is_d && rs2 == 5'd8) begin
        if (func3 != 3'd1) begin
          s0_ill = 1'b1;
        end else begin
          logic        sign, is_nan_inf, is_zero, is_sub;
          logic [10:0] exp;
          logic [51:0] mant;
          logic signed [11:0] e_unb;
          sign       = fsrc1[63];
          exp        = fsrc1[62:52];
          mant       = fsrc1[51:0];
          is_nan_inf = &exp;
          is_zero    = (exp == 11'd0) && (mant == 52'd0);
          is_sub     = (exp == 11'd0) && (mant != 52'd0);
          e_unb      = $signed({1'b0, exp}) - 12'sd1023;

          if (is_nan_inf) begin
            s0_fast_res         = 64'd0;
            s0_fast_flg[FLG_NV] = 1'b1;
          end else if (is_zero) begin
            s0_fast_res = 64'd0;
          end else if (is_sub || e_unb < 12'sd0) begin
            s0_fast_res         = 64'd0;
            s0_fast_flg[FLG_NX] = 1'b1;
          end else if (e_unb >= 12'sd84) begin
            s0_fast_res         = 64'd0;
            s0_fast_flg[FLG_NV] = 1'b1;
          end else begin
            s0_mode = M_FCVTMOD;
            s0_sign = sign;
            if (e_unb >= 12'sd52) begin
              logic [4:0] lsh5;
              lsh5         = 5'(e_unb - 12'sd52);
              s0_int_part  = {32'd0, mant[31:0] << lsh5};
              s0_sd_sub_hi = 1'b1;   // out of signed 32-bit range -> NV
            end else begin
              s0_int_part  = sh_int_rsh;
              s0_g         = sh_g;
              s0_s         = sh_s;
              s0_sd_sub_hi = 1'b0;
            end
          end
        end
      end else if (rs2 > 5'd3 || !fp_rm_valid(s0_rm)) begin
        s0_ill = 1'b1;
      end else begin
        logic        is_long, is_signed, sign;
        logic        is_nan, is_inf, is_zero, is_sub;
        logic signed [11:0] e_unb;
        logic [52:0] sig;
        logic [63:0] clamp_max, clamp_min;

        is_long   = rs2[1];
        is_signed = !rs2[0];
        if (is_long) begin
          clamp_max = is_signed ? 64'h7fff_ffff_ffff_ffff : 64'hffff_ffff_ffff_ffff;
          clamp_min = is_signed ? 64'h8000_0000_0000_0000 : 64'h0000_0000_0000_0000;
        end else begin
          clamp_max = is_signed ? 64'h0000_0000_7fff_ffff : 64'hffff_ffff_ffff_ffff;
          clamp_min = is_signed ? 64'hffff_ffff_8000_0000 : 64'h0000_0000_0000_0000;
        end

        if (is_d) begin
          sign    = fsrc1[63];
          is_nan  = (&fsrc1[62:52]) && (fsrc1[51:0] != 52'd0);
          is_inf  = (&fsrc1[62:52]) && (fsrc1[51:0] == 52'd0);
          is_zero = (fsrc1[62:0] == 63'd0);
          is_sub  = (fsrc1[62:52] == 11'd0) && (fsrc1[51:0] != 52'd0);
          e_unb   = is_sub ? -12'sd1022 : ($signed({1'b0, fsrc1[62:52]}) - 12'sd1023);
          sig     = {1'b1, fsrc1[51:0]};
        end else begin
          sign    = a32[31];
          is_nan  = (&a32[30:23]) && (a32[22:0] != 23'd0);
          is_inf  = (&a32[30:23]) && (a32[22:0] == 23'd0);
          is_zero = (a32[30:0] == 31'd0);
          is_sub  = (a32[30:23] == 8'd0) && (a32[22:0] != 23'd0);
          e_unb   = is_sub ? -12'sd126 : ($signed({4'd0, a32[30:23]}) - 12'sd127);
          sig     = {1'b1, a32[22:0], 29'd0};
        end

        if (is_nan) begin
          s0_fast_res         = clamp_max;
          s0_fast_flg[FLG_NV] = 1'b1;
        end else if (is_zero) begin
          s0_fast_res = 64'd0;
        end else if (is_inf || e_unb >= 12'sd64) begin
          s0_fast_res         = sign ? clamp_min : clamp_max;
          s0_fast_flg[FLG_NV] = 1'b1;
        end else begin
          s0_mode      = M_F2I;
          s0_sign      = sign;
          s0_is_long   = is_long;
          s0_is_signed = is_signed;
          s0_clamp_max = clamp_max;
          s0_clamp_min = clamp_min;
          if (e_unb < 12'sd0) begin
            s0_int_part = 64'd0;
            s0_g        = (!is_sub) && (e_unb == -12'sd1);
            s0_s        = is_sub || (e_unb < -12'sd1) || (|sig[51:0]);
          end else if (e_unb >= 12'sd52) begin
            s0_int_part = {11'd0, sig} << (e_unb[5:0] - 6'd52);
            s0_g        = 1'b0;
            s0_s        = 1'b0;
          end else begin
            s0_int_part = sh_int_rsh;
            s0_g        = sh_g;
            s0_s        = sh_s;
          end
        end
      end
    end else begin
      s0_ill = 1'b1;
    end
  end
  /* verilator lint_on LATCH */

  // ---- Stage 0 -> Stage 1 registers ----
  fcvt_mode_e  s1_mode_q;
  logic        s1_ill_q, s1_sd_norm_q, s1_sign_q;
  logic        s1_is_long_q, s1_is_signed_q, s1_g_q, s1_s_q, s1_tiny_after_q, s1_sd_sub_hi_q;
  logic [2:0]  s1_rm_q;
  logic [63:0] s1_fast_res_q, s1_int_part_q, s1_clamp_max_q, s1_clamp_min_q;
  logic [4:0]  s1_fast_flg_q;
  logic [22:0] s1_sd_mant_q;
  logic [28:0] s1_sd_lo_q;
  logic signed [11:0] s1_sd_es_q;

  always_ff @(posedge clk) begin
    s1_mode_q       <= s0_mode;
    s1_ill_q        <= s0_ill;
    s1_sd_norm_q    <= s0_sd_norm;
    s1_sign_q       <= s0_sign;
    s1_is_long_q    <= s0_is_long;
    s1_is_signed_q  <= s0_is_signed;
    s1_g_q          <= s0_g;
    s1_s_q          <= s0_s;
    s1_tiny_after_q <= s0_tiny_after;
    s1_sd_sub_hi_q  <= s0_sd_sub_hi;
    s1_rm_q         <= s0_rm;
    s1_fast_res_q   <= s0_fast_res;
    s1_fast_flg_q   <= s0_fast_flg;
    s1_int_part_q   <= s0_int_part;
    s1_clamp_max_q  <= s0_clamp_max;
    s1_clamp_min_q  <= s0_clamp_min;
    s1_sd_mant_q    <= s0_sd_mant;
    s1_sd_lo_q      <= s0_sd_lo;
    s1_sd_es_q      <= s0_sd_es;
  end

  // =========================================================================
  // Stage 1 (cycle t+1): IEEE-754 rounding, overflow/clamp/wrap, negate & pack
  // =========================================================================
  /* verilator lint_off LATCH */
  always_comb begin
    result  = 64'd0;
    fflags  = 5'd0;
    illegal = s1_ill_q;

    unique case (s1_mode_q)
      M_FAST: begin
        result = s1_fast_res_q;
        fflags = s1_fast_flg_q;
      end

      M_NARROW_S: begin
        logic        rinc, eff_s, tiny_after;
        logic [23:0] mant_inc;
        eff_s    = s1_s_q | (|s1_sd_lo_q);
        rinc     = fp_round_inc(s1_rm_q, s1_sign_q, s1_sd_mant_q[0], s1_g_q, eff_s);
        mant_inc = {1'b0, s1_sd_mant_q} + {23'd0, rinc};
        if (s1_sd_norm_q) begin
          logic signed [11:0] e_out;
          e_out = s1_sd_es_q + {11'd0, mant_inc[23]};
          if (e_out >= 12'sd255) begin
            logic max_fin;
            fflags[FLG_OF] = 1'b1;
            fflags[FLG_NX] = 1'b1;
            max_fin        = (s1_rm_q == 3'd1) || (s1_rm_q == 3'd2 && !s1_sign_q) || (s1_rm_q == 3'd3 && s1_sign_q);
            result         = fp_nanbox32(max_fin ? {s1_sign_q, 8'hfe, 23'h7fffff} : {s1_sign_q, 8'hff, 23'd0});
          end else begin
            fflags[FLG_NX] = s1_g_q | eff_s;
            result         = fp_nanbox32({s1_sign_q, e_out[7:0], mant_inc[22:0]});
          end
        end else begin
          tiny_after     = s1_sd_sub_hi_q
                           ? !fp_round_inc(s1_rm_q, s1_sign_q, s1_g_q, s1_sd_lo_q[28], |s1_sd_lo_q[27:0])
                           : s1_tiny_after_q;
          fflags[FLG_NX] = s1_g_q | eff_s;
          fflags[FLG_UF] = (s1_g_q | eff_s) && tiny_after;
          result         = fp_nanbox32({s1_sign_q, 7'd0, mant_inc[23], mant_inc[22:0]});
        end
      end

      M_NARROW_H: begin
        logic        rinc, eff_s, tiny_after;
        logic [10:0] mant_inc11;
        eff_s      = s1_s_q | (|s1_sd_lo_q);
        rinc       = fp_round_inc(s1_rm_q, s1_sign_q, s1_sd_mant_q[0], s1_g_q, eff_s);
        mant_inc11 = {1'b0, s1_sd_mant_q[9:0]} + {10'd0, rinc};
        if (s1_sd_norm_q) begin
          logic signed [11:0] e_out;
          e_out = s1_sd_es_q + {11'd0, mant_inc11[10]};
          if (e_out >= 12'sd31) begin
            logic max_fin;
            fflags[FLG_OF] = 1'b1;
            fflags[FLG_NX] = 1'b1;
            max_fin        = (s1_rm_q == 3'd1) || (s1_rm_q == 3'd2 && !s1_sign_q) || (s1_rm_q == 3'd3 && s1_sign_q);
            result         = fp_nanbox16(max_fin ? {s1_sign_q, 5'h1e, 10'h3ff} : {s1_sign_q, 5'h1f, 10'd0});
          end else begin
            fflags[FLG_NX] = s1_g_q | eff_s;
            result         = fp_nanbox16({s1_sign_q, e_out[4:0], mant_inc11[9:0]});
          end
        end else begin
          tiny_after     = s1_sd_sub_hi_q
                           ? !fp_round_inc(s1_rm_q, s1_sign_q, s1_g_q, s1_sd_lo_q[28], |s1_sd_lo_q[27:0])
                           : s1_tiny_after_q;
          fflags[FLG_NX] = s1_g_q | eff_s;
          fflags[FLG_UF] = (s1_g_q | eff_s) && tiny_after;
          result         = fp_nanbox16({s1_sign_q, 4'd0, mant_inc11[10], mant_inc11[9:0]});
        end
      end

      M_ROUND: begin
        if (s1_sd_norm_q) begin
          logic rinc;
          rinc           = fp_round_inc(s1_rm_q, s1_sign_q, 1'b0, s1_g_q, s1_s_q);
          result         = s1_is_long_q
                           ? (rinc ? {s1_sign_q, 11'd1023, 52'd0} : {s1_sign_q, 63'd0})
                           : fp_nanbox32(rinc ? {s1_sign_q, 8'd127, 23'd0} : {s1_sign_q, 31'd0});
          fflags[FLG_NX] = s1_is_signed_q;
        end else begin
          logic        rinc;
          /* verilator lint_off UNUSEDSIGNAL */
          logic [53:0] sum54;
          /* verilator lint_on UNUSEDSIGNAL */
          logic [10:0] exp_r, exp_r_p1;
          logic [51:0] mant_r;
          rinc           = fp_round_inc(s1_rm_q, s1_sign_q, s1_sd_sub_hi_q, s1_g_q, s1_s_q);
          sum54          = {2'b01, s1_int_part_q[51:0]} + (rinc ? {1'b0, s1_clamp_max_q[52:0]} : 54'd0);
          exp_r_p1       = s1_int_part_q[62:52] + 11'd1;
          exp_r          = sum54[53] ? exp_r_p1 : s1_int_part_q[62:52];
          mant_r         = sum54[53] ? 52'd0 : sum54[51:0];
          result         = s1_is_long_q ? {s1_sign_q, exp_r, mant_r}
                                        : fp_nanbox32({s1_sign_q, exp_r[7:0], mant_r[51:29]});
          fflags[FLG_NX] = s1_is_signed_q && (s1_g_q | s1_s_q);
        end
      end

      M_FCVTMOD: begin
        logic        ovf;
        logic [31:0] fin32;
        ovf            = s1_sd_sub_hi_q ||
                         (s1_sign_q ? (s1_int_part_q > 64'h0000_0000_8000_0000)
                                    : (s1_int_part_q > 64'h0000_0000_7fff_ffff));
        fin32          = s1_sign_q ? (32'd0 - s1_int_part_q[31:0]) : s1_int_part_q[31:0];
        result         = {{32{fin32[31]}}, fin32};
        fflags[FLG_NV] = ovf;
        fflags[FLG_NX] = !ovf && (s1_g_q | s1_s_q);
      end

      default: begin // M_F2I
        // Parallel precompute: -(x+1) == ~x (0-CPA!), -x and x+1 run in parallel from pure FFs
        logic        rinc, ovf;
        logic        hi32_nz, lo63_nz, lo31_nz, all64_1, lo63_1, lo32_1, lo31_1;
        logic [63:0] int_p1, int_neg, int_inv, fin;
        rinc    = fp_round_inc(s1_rm_q, s1_sign_q, s1_int_part_q[0], s1_g_q, s1_s_q);
        int_p1  = s1_int_part_q + 64'd1;
        int_neg = 64'd0 - s1_int_part_q;
        int_inv = ~s1_int_part_q;

        hi32_nz = |s1_int_part_q[63:32];
        lo63_nz = |s1_int_part_q[62:0];
        lo31_nz = |s1_int_part_q[30:0];
        all64_1 = &s1_int_part_q;
        lo63_1  = &s1_int_part_q[62:0];
        lo32_1  = &s1_int_part_q[31:0];
        lo31_1  = &s1_int_part_q[30:0];

        if (s1_is_long_q) begin
          if (s1_is_signed_q)
            ovf = s1_sign_q
                  ? (rinc ? s1_int_part_q[63] : (s1_int_part_q[63] && lo63_nz))
                  : (rinc ? (s1_int_part_q[63] || lo63_1) : s1_int_part_q[63]);
          else
            ovf = s1_sign_q ? (rinc || (s1_int_part_q[63] || lo63_nz)) : (rinc && all64_1);
        end else begin
          if (s1_is_signed_q)
            ovf = s1_sign_q
                  ? (hi32_nz || (rinc ? s1_int_part_q[31] : (s1_int_part_q[31] && lo31_nz)))
                  : (hi32_nz || s1_int_part_q[31] || (rinc && lo31_1));
          else
            ovf = s1_sign_q ? (rinc || (s1_int_part_q[63] || lo63_nz)) : (hi32_nz || (rinc && lo32_1));
        end
        if (ovf) begin
          result         = s1_sign_q ? s1_clamp_min_q : s1_clamp_max_q;
          fflags[FLG_NV] = 1'b1;
        end else begin
          fin            = s1_sign_q ? (rinc ? int_inv : int_neg) : (rinc ? int_p1 : s1_int_part_q);
          result         = s1_is_long_q ? fin : {{32{fin[31]}}, fin[31:0]};
          fflags[FLG_NX] = s1_g_q | s1_s_q;
        end
      end
    endcase
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
