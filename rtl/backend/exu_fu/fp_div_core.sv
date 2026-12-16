// Ref: back-end/Exu/include/Fu.h  FuKind::FDIV (operation class); arithmetic checked against SoftFloat.
// Synthesizable iterative RV64FD FDIV & FSQRT core:
//   fdiv.s (11 cyc), fsqrt.s (13 cyc), fdiv.d (19 cyc), fsqrt.d (23 cyc).
// S0 (accept): decode, special cases, parallel clz64 & unbiased exp (reuses rem/dvs/quo regs; +1b prep_q).
// S1 (1st run): pure-FF subnormal shift + pre-align + FDIV single-level Radix-4 (q0,q1,q2).
// Run loop: 3 restoring bits/cycle (S div 8, S sqrt 9, D div 17, D sqrt 18), then holds until complete.
// Bit-exact against Berkeley SoftFloat (verified by scripts/fp_synth_check.sh & tests/fp_div_0cyc_eq).
`default_nettype none
module fp_div_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic        clk,
  input  logic        rst_n,
  input  logic        accept,
  input  logic        run,
  input  logic [2:0]  func3,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] imm,        // imm[11:5]=funct7, imm[4:0]=rs2
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0] fsrc1,
  input  logic [63:0] fsrc2,
  input  logic [2:0]  frm,
  output logic [63:0] result,
  output logic [4:0]  fflags,
  output logic        illegal
);

  // ---- state ----
  logic               prep_q;
  logic               is_d_q, is_sqrt_q, ill_q, spec_q, sgn_q;
  logic [2:0]         rm_q;
  logic [63:0]        spec_res_q;
  logic [4:0]         spec_flg_q;
  logic signed [12:0] exp_q;
  logic [4:0]         iters_left_q;
  logic [57:0]        rem_q;       // prep_q=1: {lza[5:0], ma_raw[51:0]}; run: remainder
  logic [56:0]        dvs_q;       // prep_q=1: {5'd0, mb_raw[51:0]}; div: divisor; sqrt: root Q
  logic [55:0]        quo_q;       // prep_q=1: {22'd0, ezb, eza, lzb[5:0], eb[12:0], ea[12:0]}; div: quo; sqrt: b_k

  // Helper: S0 unpack, classify, parallel clz64 & unbiased exp (no barrel shift in S0)
  task automatic unpack_s0(
    input  logic        is_d,
    input  logic [63:0] raw,
    output logic        sgn,
    output logic        e_zero,
    output logic [51:0] m_raw,
    output logic [5:0]  lz,
    output logic signed [12:0] e_unb,
    output logic        is_zero,
    output logic        is_inf,
    output logic        is_nan,
    output logic        is_snan
  );
    logic [31:0] u32;
    logic [10:0] e_raw;
    logic [51:0] m_fast;
    logic        e_max, m_zero;
    /* verilator lint_off UNUSEDSIGNAL */  // lz7[6] only set when m_fast==0 (handled by special-case path)
    logic [6:0]  lz7;
    /* verilator lint_on UNUSEDSIGNAL */
    logic signed [12:0] bias, e_norm, e_sub;

    u32    = fp_unbox32(raw);
    m_fast = is_d ? raw[51:0] : {raw[22:0], 29'd0};
    if (is_d) begin
      sgn   = raw[63];
      e_raw = raw[62:52];
      m_raw = raw[51:0];
      e_max = &raw[62:52];
    end else begin
      sgn   = u32[31];
      e_raw = {3'd0, u32[30:23]};
      m_raw = {u32[22:0], 29'd0};
      e_max = &u32[30:23];
    end
    e_zero  = (e_raw == 11'd0);
    m_zero  = (m_raw == 52'd0);
    is_zero = e_zero && m_zero;
    is_inf  = e_max  && m_zero;
    is_nan  = e_max  && !m_zero;
    is_snan = is_nan && !m_raw[51];

    // Bypass 32-bit NaN-box AND for clz64: unboxed S forces is_nan=1 -> acc_spec=1, prep_q=0
    lz7    = clz64({m_fast, 12'd0});
    lz     = lz7[5:0];
    bias   = is_d ? 13'sd1023 : 13'sd127;
    e_norm = $signed({2'd0, e_raw}) - bias;
    e_sub  = -bias - $signed({7'd0, lz});
    e_unb  = e_zero ? e_sub : e_norm;
  endtask

  // ---- S0 accept-cycle: decode, special cases, clz64 & unbiased exp ----
  logic               acc_prep;
  logic               acc_is_d, acc_is_sqrt, acc_ill, acc_spec, acc_sgn;
  logic [2:0]         acc_rm;
  logic [63:0]        acc_spec_res;
  logic [4:0]         acc_spec_flg;
  logic [57:0]        acc_rem;
  logic [56:0]        acc_dvs;
  logic [55:0]        acc_quo;

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [6:0]  funct7;
    logic [4:0]  funct5, rs2;
    logic [1:0]  fmt;
    logic        sa, sb, eza, ezb, az, ai, an, asn, bz, bi, bn, bsn;
    logic [51:0] ma_raw, mb_raw;
    logic [5:0]  lza, lzb;
    logic signed [12:0] ea, eb;

    funct7      = imm[11:5];
    rs2         = imm[4:0];
    fmt         = funct7[1:0];
    funct5      = funct7[6:2];
    acc_is_d    = (fmt == 2'd1);
    acc_is_sqrt = (funct5 == 5'h0b);
    acc_rm      = fp_resolve_rm(func3, frm);

    acc_ill = (fmt > 2'd1) || !fp_rm_valid(acc_rm) ||
              !((funct5 == 5'h03) || (funct5 == 5'h0b && rs2 == 5'd0));

    unpack_s0(acc_is_d, fsrc1, sa, eza, ma_raw, lza, ea, az, ai, an, asn);
    unpack_s0(acc_is_d, fsrc2, sb, ezb, mb_raw, lzb, eb, bz, bi, bn, bsn);

    acc_spec     = 1'b0;
    acc_spec_res = 64'd0;
    acc_spec_flg = 5'd0;
    acc_sgn      = acc_is_sqrt ? sa : (sa ^ sb);

    if (acc_is_sqrt) begin
      if (an || (sa && !az)) begin
        acc_spec             = 1'b1;
        acc_spec_res         = acc_is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
        acc_spec_flg[FLG_NV] = asn || (!an && sa && !az);
      end else if (ai) begin
        acc_spec     = 1'b1;
        acc_spec_res = acc_is_d ? {1'b0, 11'h7ff, 52'd0} : fp_nanbox32({1'b0, 8'hff, 23'd0});
      end else if (az) begin
        acc_spec     = 1'b1;
        acc_spec_res = acc_is_d ? {sa, 63'd0} : fp_nanbox32({sa, 31'd0});
      end
    end else begin
      if (an || bn || (az && bz) || (ai && bi)) begin
        acc_spec             = 1'b1;
        acc_spec_res         = acc_is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
        acc_spec_flg[FLG_NV] = asn || bsn || (!an && !bn && ((az && bz) || (ai && bi)));
      end else if (bz) begin
        acc_spec             = 1'b1;
        acc_spec_res         = acc_is_d ? {acc_sgn, 11'h7ff, 52'd0} : fp_nanbox32({acc_sgn, 8'hff, 23'd0});
        acc_spec_flg[FLG_DZ] = !ai;
      end else if (ai) begin
        acc_spec     = 1'b1;
        acc_spec_res = acc_is_d ? {acc_sgn, 11'h7ff, 52'd0} : fp_nanbox32({acc_sgn, 8'hff, 23'd0});
      end else if (az || bi) begin
        acc_spec     = 1'b1;
        acc_spec_res = acc_is_d ? {acc_sgn, 63'd0} : fp_nanbox32({acc_sgn, 31'd0});
      end
    end

    acc_prep = !acc_ill && !acc_spec;
    acc_rem  = {lza, ma_raw};
    acc_dvs  = {5'd0, mb_raw};
    acc_quo  = {22'd0, ezb, eza, lzb, eb, ea};
  end
  /* verilator lint_on LATCH */

  // ---- S1 prep-cycle (pure FF inputs): subnormal barrel shift + pre-align + FDIV Radix-4 (q0,q1,q2) ----
  logic signed [12:0] s1_exp;
  logic [4:0]         s1_iters;
  logic [57:0]        s1_rem;
  logic [56:0]        s1_dvs;
  logic [55:0]        s1_quo;

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [51:0] ma_raw_s1, mb_raw_s1;
    logic [5:0]  lza_s1, lzb_s1;
    logic        eza_s1, ezb_s1;
    logic signed [12:0] ea_s1, eb_s1;
    /* verilator lint_off UNUSEDSIGNAL */  // normalisation keeps top 53b; trial diffs inspect sign bit [MSB]
    logic [63:0] norm_a, norm_b;
    logic [53:0] diff_ge, diff_lt;
    logic [55:0] d1, d2, d3;
    logic [54:0] r4;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [52:0] ma, mb, rem0, rem2;
    logic [54:0] mb3;
    logic        ma_lt_mb;
    logic [1:0]  q12;
    logic signed [12:0] exp_div0, exp_div1;

    ma_raw_s1 = rem_q[51:0];
    lza_s1    = rem_q[57:52];
    mb_raw_s1 = dvs_q[51:0];
    ea_s1     = $signed(quo_q[12:0]);
    eb_s1     = $signed(quo_q[25:13]);
    lzb_s1    = quo_q[31:26];
    eza_s1    = quo_q[32];
    ezb_s1    = quo_q[33];

    norm_a = {ma_raw_s1, 12'd0} << lza_s1;
    norm_b = {mb_raw_s1, 12'd0} << lzb_s1;
    ma     = eza_s1 ? norm_a[63:11] : {1'b1, ma_raw_s1};
    mb     = ezb_s1 ? norm_b[63:11] : {1'b1, mb_raw_s1};

    // Parallel pre-align (ma - mb, 2*ma - mb, 3*mb) and exponent diff
    diff_ge  = {1'b0, ma} - {1'b0, mb};
    diff_lt  = {ma, 1'b0} - {1'b0, mb};
    mb3      = {2'd0, mb} + {1'd0, mb, 1'b0};
    ma_lt_mb = diff_ge[53];
    rem0     = ma_lt_mb ? diff_lt[52:0] : diff_ge[52:0];
    exp_div0 = ea_s1 - eb_s1;
    exp_div1 = ea_s1 - eb_s1 - 13'sd1;

    // Single-level parallel Radix-4 step: 4*rem0 vs {1,2,3}*mb -> (q1, q2) and rem2 < mb
    r4 = {rem0, 2'b00};
    d1 = {1'b0, r4} - {3'd0, mb};
    d2 = {1'b0, r4} - {2'd0, mb, 1'b0};
    d3 = {1'b0, r4} - {1'b0, mb3};
    if (!d3[55]) begin
      q12  = 2'b11;
      rem2 = d3[52:0];
    end else if (!d2[55]) begin
      q12  = 2'b10;
      rem2 = d2[52:0];
    end else if (!d1[55]) begin
      q12  = 2'b01;
      rem2 = d1[52:0];
    end else begin
      q12  = 2'b00;
      rem2 = r4[52:0];
    end

    if (is_sqrt_q) begin
      logic [57:0] rad;
      if (ea_s1[0]) begin
        rad    = {2'd0, ma, 3'd0};
        s1_exp = (ea_s1 - 13'sd1) >>> 1;
      end else begin
        rad    = {3'd0, ma, 2'd0};
        s1_exp = ea_s1 >>> 1;
      end
      s1_iters = is_d_q ? 5'd18 : 5'd9;
      s1_rem   = rad - (58'd1 << 54);
      s1_dvs   = 57'd1 << 54;   // Q0 = 1.0
      s1_quo   = 56'd1 << 53;   // b1 one-hot
    end else begin
      s1_exp   = ma_lt_mb ? exp_div1 : exp_div0;
      s1_iters = is_d_q ? 5'd17 : 5'd8;  // D: 3+17*3=54b (q0+52m+g); S: 3+8*3=27b (q0+23m+g+2s)
      s1_rem   = {5'd0, rem2};
      s1_dvs   = {4'd0, mb};
      s1_quo   = {53'd0, 1'b1, q12};     // q0=1, q1, q2
    end
  end
  /* verilator lint_on LATCH */

  // ---- run-cycle: 3 restoring steps per cycle ----
  logic [57:0] run_rem;
  logic [56:0] run_dvs;
  logic [55:0] run_quo;

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [57:0] r, r_sh, trial;
    logic [58:0] diff;
    logic [56:0] q_sq;
    logic [55:0] q_dv, bk;
    logic        fits;

    r    = rem_q;
    q_sq = dvs_q;
    q_dv = quo_q;
    bk   = quo_q;

    if (run && !spec_q && !ill_q && !prep_q && (iters_left_q != 5'd0)) begin
      for (int s = 0; s < 3; s++) begin
        r_sh  = r << 1;
        trial = is_sqrt_q ? ({q_sq, 1'b0} | {2'd0, bk}) : {1'b0, dvs_q};
        diff  = {1'b0, r_sh} - {1'b0, trial};
        fits  = !diff[58];
        r     = fits ? diff[57:0] : r_sh;
        if (is_sqrt_q) begin
          if (fits) q_sq = q_sq | {1'b0, bk};
          bk = bk >> 1;
        end else begin
          q_dv = {q_dv[54:0], fits};
        end
      end
    end

    run_rem = r;
    run_dvs = is_sqrt_q ? q_sq : dvs_q;
    run_quo = is_sqrt_q ? bk   : q_dv;
  end
  /* verilator lint_on LATCH */

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      prep_q       <= 1'b0;
      is_d_q       <= 1'b0;
      is_sqrt_q    <= 1'b0;
      ill_q        <= 1'b0;
      spec_q       <= 1'b0;
      sgn_q        <= 1'b0;
      rm_q         <= 3'd0;
      spec_res_q   <= 64'd0;
      spec_flg_q   <= 5'd0;
      exp_q        <= 13'sd0;
      iters_left_q <= 5'd0;
      rem_q        <= 58'd0;
      dvs_q        <= 57'd0;
      quo_q        <= 56'd0;
    end else if (accept) begin
      prep_q       <= acc_prep;
      is_d_q       <= acc_is_d;
      is_sqrt_q    <= acc_is_sqrt;
      ill_q        <= acc_ill;
      spec_q       <= acc_spec;
      sgn_q        <= acc_sgn;
      rm_q         <= acc_rm;
      spec_res_q   <= acc_spec_res;
      spec_flg_q   <= acc_spec_flg;
      exp_q        <= 13'sd0;
      iters_left_q <= 5'd0;
      rem_q        <= acc_rem;
      dvs_q        <= acc_dvs;
      quo_q        <= acc_quo;
    end else if (run && !spec_q && !ill_q && prep_q) begin
      prep_q       <= 1'b0;
      exp_q        <= s1_exp;
      iters_left_q <= s1_iters;
      rem_q        <= s1_rem;
      dvs_q        <= s1_dvs;
      quo_q        <= s1_quo;
    end else if (run && !spec_q && !ill_q && (iters_left_q != 5'd0)) begin
      iters_left_q <= iters_left_q - 5'd1;
      rem_q        <= run_rem;
      dvs_q        <= run_dvs;
      quo_q        <= run_quo;
    end
  end

  // ---- result rounding & packing (valid when complete) ----
  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic [54:0] sig55;   // [54]=1 (MSB), [53:2]=52-bit mantissa (S in [53:31]), [1]=guard, [0]=sticky
    logic        rem_nz;

    result  = 64'd0;
    fflags  = 5'd0;
    illegal = ill_q;
    rem_nz  = (rem_q != 58'd0);

    if (is_sqrt_q) begin
      // dvs_q[54:0] holds root scaled by 2^54 (55 bits: [54]=1, [53:2]=52b mant, [1]=g, [0]=s0)
      sig55 = {dvs_q[54:1], dvs_q[0] | rem_nz};
    end else if (is_d_q) begin
      // S1 yields 3 bits (q0,q1,q2) + 17*3 = 51 bits -> quo_q[53]=1, [52:1]=52b mant, [0]=g, rem_nz=exact sticky
      sig55 = {quo_q[53:0], rem_nz};
    end else begin
      // S div: S1 yields 3 bits (q0,q1,q2) + 8*3 = 24 bits -> quo_q[26]=1, [25:3]=23b mant, [2]=g, [1:0]|rem_nz=s
      sig55 = {quo_q[26:3], 29'd0, quo_q[2], (|quo_q[1:0]) | rem_nz};
    end

    if (ill_q) begin
      result = 64'd0;
      fflags = 5'd0;
    end else if (spec_q) begin
      result = spec_res_q;
      fflags = spec_flg_q;
    end else if (is_d_q) begin
      logic signed [12:0] e_biased;
      e_biased = exp_q + 13'sd1023;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [52:0] mant_inc;
        logic signed [12:0] e_out;
        g        = sig55[1];
        s        = sig55[0];
        rinc     = fp_round_inc(rm_q, sgn_q, sig55[2], g, s);
        mant_inc = {1'b0, sig55[53:2]} + {52'd0, rinc};
        e_out    = e_biased + {12'd0, mant_inc[52]};
        if (e_out >= 13'sd2047) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (rm_q == 3'd1) || (rm_q == 3'd2 && !sgn_q) || (rm_q == 3'd3 && sgn_q);
          result         = max_fin ? {sgn_q, 11'h7fe, 52'hffff_ffff_ffff_f} : {sgn_q, 11'h7ff, 52'd0};
        end else begin
          fflags[FLG_NX] = g | s;
          result         = {sgn_q, e_out[10:0], mant_inc[51:0]};
        end
      end else begin
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */  // the rounding shift drops its top bit / low bits by design
        logic [54:0] shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [52:0] mant_inc;
        rsh = 13'd1 - e_biased;
        if (rsh >= 13'd55) begin
          shifted = 55'd0;
          g       = 1'b0;
          s       = 1'b1;
        end else begin
          shifted = sig55 >> rsh[5:0];
          smask   = (55'd1 << rsh[5:0]) - 55'd1;
          lost    = (sig55 & smask) != 55'd0;
          g       = shifted[1];
          s       = shifted[0] | lost;
        end
        rinc       = fp_round_inc(rm_q, sgn_q, shifted[2], g, s);
        mant_inc   = {1'b0, shifted[53:2]} + {52'd0, rinc};
        tiny_after = !((e_biased == 13'sd0) && (&sig55[53:2]) &&
                       fp_round_inc(rm_q, sgn_q, sig55[2], sig55[1], sig55[0]));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = {sgn_q, 10'd0, mant_inc[52], mant_inc[51:0]};
      end
    end else begin
      // Single precision
      logic signed [12:0] e_biased;
      logic [25:0]        sig26;
      e_biased = exp_q + 13'sd127;
      if (is_sqrt_q) sig26 = {dvs_q[54:31], dvs_q[30], (|dvs_q[29:0]) | rem_nz};
      else           sig26 = {sig55[54:31], sig55[1], sig55[0]};
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [23:0] mant_inc;
        logic signed [12:0] e_out;
        g        = sig26[1];
        s        = sig26[0];
        rinc     = fp_round_inc(rm_q, sgn_q, sig26[2], g, s);
        mant_inc = {1'b0, sig26[24:2]} + {23'd0, rinc};
        e_out    = e_biased + {12'd0, mant_inc[23]};
        if (e_out >= 13'sd255) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (rm_q == 3'd1) || (rm_q == 3'd2 && !sgn_q) || (rm_q == 3'd3 && sgn_q);
          result         = fp_nanbox32(max_fin ? {sgn_q, 8'hfe, 23'h7fffff} : {sgn_q, 8'hff, 23'd0});
        end else begin
          fflags[FLG_NX] = g | s;
          result         = fp_nanbox32({sgn_q, e_out[7:0], mant_inc[22:0]});
        end
      end else begin
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */  // the rounding shift drops its top bit / low bits by design
        logic [25:0] shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [23:0] mant_inc;
        rsh = 13'd1 - e_biased;
        if (rsh >= 13'd26) begin
          shifted = 26'd0;
          g       = 1'b0;
          s       = 1'b1;
        end else begin
          shifted = sig26 >> rsh[4:0];
          smask   = (26'd1 << rsh[4:0]) - 26'd1;
          lost    = (sig26 & smask) != 26'd0;
          g       = shifted[1];
          s       = shifted[0] | lost;
        end
        rinc       = fp_round_inc(rm_q, sgn_q, shifted[2], g, s);
        mant_inc   = {1'b0, shifted[24:2]} + {23'd0, rinc};
        tiny_after = !((e_biased == 13'sd0) && (&sig26[24:2]) &&
                       fp_round_inc(rm_q, sgn_q, sig26[2], sig26[1], sig26[0]));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = fp_nanbox32({sgn_q, 7'd0, mant_inc[23], mant_inc[22:0]});
      end
    end
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
