// Ref: back-end/Exu/include/Fu.h  FuKind::FMISC (operation class); arithmetic checked against SoftFloat.
// Synthesizable 2-stage pipelined RV64FD FCVT core: fcvt.s.d, fcvt.d.s, fcvt.{w,wu,l,lu}.{s,d}.
// Latency = 2 cycles (accept at t, result valid at t+1, matching FP_MISC_LAT = 2).
// Bit-exact against Berkeley SoftFloat (verified by scripts/fp_synth_check.sh).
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

  // =========================================================================
  // Stage 0 (cycle t): decode, special cases, fcvt.d.s, and FCVT shifts
  // =========================================================================
  logic        s0_fast, s0_ill, s0_is_sd, s0_sd_norm, s0_sign;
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
    logic        is_d;
    logic [31:0] a32;

    funct7  = imm[11:5];
    rs2     = imm[4:0];
    fmt     = funct7[1:0];
    funct5  = funct7[6:2];
    is_d    = (fmt == 2'd1);
    s0_rm   = fp_resolve_rm(func3, frm);
    a32     = fp_unbox32(fsrc1);

    s0_fast       = 1'b0;
    s0_ill        = 1'b0;
    s0_is_sd      = 1'b0;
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

    if (fmt > 2'd1 || !fp_rm_valid(s0_rm)) begin
      s0_fast = 1'b1;
      s0_ill  = 1'b1;
    end else if (funct5 == 5'h08) begin
      // ---- FCVT.D.S (is_d=1, rs2=0) and FCVT.S.D (is_d=0, rs2=1) ----
      if (is_d) begin
        s0_fast = 1'b1;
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
        if (rs2 != 5'd1) begin
          s0_fast = 1'b1;
          s0_ill  = 1'b1;
        end else begin
          logic        sa;
          logic [10:0] ea;
          logic [51:0] ma;
          sa = fsrc1[63];
          ea = fsrc1[62:52];
          ma = fsrc1[51:0];
          if (&ea) begin
            s0_fast = 1'b1;
            if (ma != 52'd0) begin
              s0_fast_res         = fp_nanbox32(CANON_NAN32);
              s0_fast_flg[FLG_NV] = !ma[51];
            end else begin
              s0_fast_res = fp_nanbox32({sa, 8'hff, 23'd0});
            end
          end else if (ea == 11'd0 && ma == 52'd0) begin
            s0_fast     = 1'b1;
            s0_fast_res = fp_nanbox32({sa, 31'd0});
          end else begin
            logic signed [11:0] e_s;
            s0_is_sd = 1'b1;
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
                shifted = 54'd0;
                s0_g    = 1'b0;
                s0_s    = 1'b1;
                s0_sd_lo = 29'd0;
              end else begin
                shifted = sig54 >> rsh[4:0];
                // Replace 54b (1<<rsh)-1 subtractor with direct bit comparison, push 29b OR to S1
                for (int b = 0; b < 26; b++) begin
                  if (b < int'(rsh[4:0])) lost = lost | sig54[b];
                end
                s0_g     = shifted[29];
                s0_s     = lost;
                s0_sd_lo = shifted[28:0];
              end
              s0_sd_mant    = shifted[52:30];
              // Defer tiny-after-rounding increment/check to S1 (cuts S0 critical path!)
              s0_sd_sub_hi  = (e_s == 12'sd0) && (&ma[51:29]);
              s0_tiny_after = !s0_sd_sub_hi;
            end
          end
        end
      end
    end else if (funct5 == 5'h18) begin
      // ---- FCVT.{W,WU,L,LU}.{S,D} ----
      if (rs2 > 5'd3) begin
        s0_fast = 1'b1;
        s0_ill  = 1'b1;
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
          s0_fast             = 1'b1;
          s0_fast_res         = clamp_max;
          s0_fast_flg[FLG_NV] = 1'b1;
        end else if (is_zero) begin
          s0_fast     = 1'b1;
          s0_fast_res = 64'd0;
        end else if (is_inf || e_unb >= 12'sd64) begin
          s0_fast             = 1'b1;
          s0_fast_res         = sign ? clamp_min : clamp_max;
          s0_fast_flg[FLG_NV] = 1'b1;
        end else begin
          s0_is_sd     = 1'b0;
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
            logic [5:0]  rsh;
            logic [52:0] smask;
            rsh         = 6'd52 - e_unb[5:0];
            s0_int_part = {11'd0, sig} >> rsh;
            s0_g        = sig[rsh - 6'd1];
            smask       = (rsh > 6'd1) ? ((53'd1 << (rsh - 6'd1)) - 53'd1) : 53'd0;
            s0_s        = (sig & smask) != 53'd0;
          end
        end
      end
    end else begin
      s0_fast = 1'b1;
      s0_ill  = 1'b1;
    end
  end
  /* verilator lint_on LATCH */

  // ---- Stage 0 -> Stage 1 registers ----
  logic        s1_fast_q, s1_ill_q, s1_is_sd_q, s1_sd_norm_q, s1_sign_q;
  logic        s1_is_long_q, s1_is_signed_q, s1_g_q, s1_s_q, s1_tiny_after_q, s1_sd_sub_hi_q;
  logic [2:0]  s1_rm_q;
  logic [63:0] s1_fast_res_q, s1_int_part_q, s1_clamp_max_q, s1_clamp_min_q;
  logic [4:0]  s1_fast_flg_q;
  logic [22:0] s1_sd_mant_q;
  logic [28:0] s1_sd_lo_q;
  logic signed [11:0] s1_sd_es_q;

  always_ff @(posedge clk) begin
    s1_fast_q       <= s0_fast;
    s1_ill_q        <= s0_ill;
    s1_is_sd_q      <= s0_is_sd;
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
  // Stage 1 (cycle t+1): IEEE-754 rounding, overflow/clamp, negate & pack
  // =========================================================================
  /* verilator lint_off LATCH */
  always_comb begin
    result  = 64'd0;
    fflags  = 5'd0;
    illegal = s1_ill_q;

    if (s1_fast_q) begin
      result = s1_fast_res_q;
      fflags = s1_fast_flg_q;
    end else if (s1_is_sd_q) begin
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
        // For e_s == 0 & all-1s mantissa (rsh==1): ma[29]=s1_g_q, ma[28]=s1_sd_lo_q[28], ma[27:0]=s1_sd_lo_q[27:0]
        tiny_after     = s1_sd_sub_hi_q
                         ? !fp_round_inc(s1_rm_q, s1_sign_q, s1_g_q, s1_sd_lo_q[28], |s1_sd_lo_q[27:0])
                         : s1_tiny_after_q;
        fflags[FLG_NX] = s1_g_q | eff_s;
        fflags[FLG_UF] = (s1_g_q | eff_s) && tiny_after;
        result         = fp_nanbox32({s1_sign_q, 7'd0, mant_inc[23], mant_inc[22:0]});
      end
    end else begin
      logic        rinc, ovf;
      logic [64:0] mag_r;
      rinc  = fp_round_inc(s1_rm_q, s1_sign_q, s1_int_part_q[0], s1_g_q, s1_s_q);
      mag_r = {1'b0, s1_int_part_q} + {64'd0, rinc};
      if (s1_is_long_q) begin
        if (s1_is_signed_q)
          ovf = s1_sign_q ? (mag_r > 65'h0_8000_0000_0000_0000) : (mag_r > 65'h0_7fff_ffff_ffff_ffff);
        else
          ovf = (s1_sign_q && (mag_r != 65'd0)) || (!s1_sign_q && mag_r[64]);
      end else begin
        if (s1_is_signed_q)
          ovf = s1_sign_q ? (mag_r > 65'h0_0000_0000_8000_0000) : (mag_r > 65'h0_0000_0000_7fff_ffff);
        else
          ovf = (s1_sign_q && (mag_r != 65'd0)) || (!s1_sign_q && (mag_r > 65'h0_0000_0000_ffff_ffff));
      end
      if (ovf) begin
        result         = s1_sign_q ? s1_clamp_min_q : s1_clamp_max_q;
        fflags[FLG_NV] = 1'b1;
      end else begin
        logic [63:0] fin;
        fin            = s1_sign_q ? (64'd0 - mag_r[63:0]) : mag_r[63:0];
        result         = s1_is_long_q ? fin : {{32{fin[31]}}, fin[31:0]};
        fflags[FLG_NX] = s1_g_q | s1_s_q;
      end
    end
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
