// Ref: back-end/Exu/include/Fu.h  FuKind::FMA (operation class); arithmetic checked against SoftFloat.
// Synthesizable 6-stage pipelined RV64FD FMA core:
//   fmadd / fmsub / fnmsub / fnmadd / fadd / fsub / fmul (single & double precision).
// Latency = 6 cycles (accept at t, result valid at t+5, matching FP_FMA_LAT = 6).
// Bit-exact against Berkeley SoftFloat (verified by scripts/fp_synth_check.sh).
`default_nettype none
module fp_fma_core
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
#(
`ifdef SYNTHESIS
  parameter bit STRUCT = 1'b1
`else
  parameter bit STRUCT = 1'b0
`endif
) (
  input  logic        clk,
  input  logic [2:0]  func3,
  /* verilator lint_off UNUSEDSIGNAL */
  input  logic [31:0] imm,        // imm[16:12]=op5, imm[11:5]=funct7, imm[4:0]=rs2
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [63:0] fsrc1,
  input  logic [63:0] fsrc2,
  input  logic [63:0] fsrc3,
  input  logic [2:0]  frm,
  output logic [63:0] result,
  output logic [4:0]  fflags,
  output logic        illegal
);

  // =========================================================================
  // Stage 0 (cycle t): decode, reduce fadd/fsub/fmul -> FMA, unpack & norm
  // =========================================================================
  logic [4:0]  op5, funct5;
  logic [6:0]  funct7;
  logic [1:0]  fmt;
  logic        s0_is_d, s0_illegal;
  logic [2:0]  s0_rm;

  logic        s0_sa, s0_sb, s0_sc, s0_sp;
  logic signed [12:0] s0_ea, s0_eb, s0_ec;
  logic [52:0] s0_ma, s0_mb, s0_mc;
  logic        s0_az, s0_bz, s0_cz;
  logic        s0_spec;
  logic [63:0] s0_spec_res;
  logic [4:0]  s0_spec_flg;

  // Helper: unpack S or D operand into normalized 53-bit significand + signed unbiased exp
  task automatic unpack_fp(
    input  logic        is_d,
    input  logic [63:0] raw,
    output logic        sgn,
    output logic signed [12:0] e_unb,
    output logic [52:0] sig,
    output logic        is_zero,
    output logic        is_inf,
    output logic        is_nan,
    output logic        is_snan
  );
    logic [31:0] u32;
    logic [10:0] e_raw;
    logic [51:0] m_raw;
    logic        e_max, e_zero, m_zero;
    u32 = fp_unbox32(raw);
    if (is_d) begin
      sgn    = raw[63];
      e_raw  = raw[62:52];
      m_raw  = raw[51:0];
      e_max  = &raw[62:52];
    end else begin
      sgn    = u32[31];
      e_raw  = {3'd0, u32[30:23]};
      m_raw  = {u32[22:0], 29'd0};
      e_max  = &u32[30:23];
    end
    e_zero  = (e_raw == 11'd0);
    m_zero  = (m_raw == 52'd0);
    is_zero = e_zero && m_zero;
    is_inf  = e_max  && m_zero;
    is_nan  = e_max  && !m_zero;
    is_snan = is_nan && !m_raw[51];

    if (is_zero || is_inf || is_nan) begin
      e_unb = 13'sd0;
      sig   = 53'd0;
    end else if (e_zero) begin
      // Subnormal: normalize left so sig[52] == 1
      logic [6:0]  lz;
      /* verilator lint_off UNUSEDSIGNAL */  // carry-out / normalisation bits not needed by the result
      logic [63:0] norm64;
      /* verilator lint_on UNUSEDSIGNAL */
      lz     = clz64({m_raw, 12'd0});   // 0..51
      norm64 = {m_raw, 12'd0} << lz[5:0];
      sig    = norm64[63:11];           // norm64[63] == 1
      e_unb  = (is_d ? -13'sd1023 : -13'sd127) - $signed({6'd0, lz});
    end else begin
      sig   = {1'b1, m_raw};
      e_unb = $signed({2'd0, e_raw}) - (is_d ? 13'sd1023 : 13'sd127);
    end
  endtask

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic        is_fma_op, is_add, is_sub, is_mul;
    logic        neg_a, neg_c;
    logic [63:0] raw_a, raw_b, raw_c;
    logic        az, ai, an, asn, bz, bi, bn, bsn, cz, ci, cn, csn;
    logic        sp, prod_zero, prod_inf, inv_mul, inv_add;

    op5    = imm[16:12];
    funct7 = imm[11:5];
    fmt    = funct7[1:0];
    funct5 = funct7[6:2];
    s0_is_d = (fmt == 2'd1);
    s0_rm   = fp_resolve_rm(func3, frm);

    is_fma_op = (op5 >= 5'h10 && op5 <= 5'h13);
    is_add    = (op5 == 5'h14) && (funct5 == 5'h00);
    is_sub    = (op5 == 5'h14) && (funct5 == 5'h01);
    is_mul    = (op5 == 5'h14) && (funct5 == 5'h02);

    s0_illegal = (fmt > 2'd1) || !fp_rm_valid(s0_rm) || !(is_fma_op || is_add || is_sub || is_mul);

    neg_a = (op5 == 5'h12) || (op5 == 5'h13);
    neg_c = (op5 == 5'h11) || (op5 == 5'h13) || is_sub;

    // Reduce fadd/fsub -> a * 1.0 +/- b, fmul -> a * b + 0.0
    raw_a = fsrc1;
    raw_b = (is_add || is_sub) ? (s0_is_d ? 64'h3ff0_0000_0000_0000 : fp_nanbox32(32'h3f80_0000)) : fsrc2;
    raw_c = (is_add || is_sub) ? fsrc2 :
            is_mul             ? (s0_is_d ? 64'd0 : fp_nanbox32(32'd0)) :
                                 fsrc3;

    unpack_fp(s0_is_d, raw_a, s0_sa, s0_ea, s0_ma, az, ai, an, asn);
    unpack_fp(s0_is_d, raw_b, s0_sb, s0_eb, s0_mb, bz, bi, bn, bsn);
    unpack_fp(s0_is_d, raw_c, s0_sc, s0_ec, s0_mc, cz, ci, cn, csn);

    if (neg_a) s0_sa = ~s0_sa;
    if (neg_c) s0_sc = ~s0_sc;
    sp = s0_sa ^ s0_sb;
    // For fmul, set zero addend sign equal to product sign so +0/-0 follows exact IEEE fmul sign
    if (is_mul) s0_sc = sp;

    s0_sp = sp;
    s0_az = az;
    s0_bz = bz;
    s0_cz = cz;

    // Special-case resolution (NaN, 0*Inf, Inf-Inf, Inf, 0+0)
    prod_zero = az || bz;
    prod_inf  = (ai && !bz && !bn) || (bi && !az && !an);
    inv_mul   = (az && bi) || (bz && ai);
    inv_add   = prod_inf && ci && (sp != s0_sc);

    s0_spec     = 1'b0;
    s0_spec_res = 64'd0;
    s0_spec_flg = 5'd0;

    if (an || bn || cn || inv_mul || inv_add) begin
      s0_spec               = 1'b1;
      s0_spec_res           = s0_is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
      s0_spec_flg[FLG_NV]   = asn || bsn || csn || inv_mul || inv_add;
    end else if (prod_inf) begin
      s0_spec     = 1'b1;
      s0_spec_res = s0_is_d ? {sp, 11'h7ff, 52'd0} : fp_nanbox32({sp, 8'hff, 23'd0});
    end else if (ci) begin
      s0_spec     = 1'b1;
      s0_spec_res = s0_is_d ? {s0_sc, 11'h7ff, 52'd0} : fp_nanbox32({s0_sc, 8'hff, 23'd0});
    end else if (prod_zero && cz) begin
      logic z_sgn;
      z_sgn       = (sp == s0_sc) ? sp : (s0_rm == 3'd2);
      s0_spec     = 1'b1;
      s0_spec_res = s0_is_d ? {z_sgn, 63'd0} : fp_nanbox32({z_sgn, 31'd0});
    end
  end
  /* verilator lint_on LATCH */

  // ---- Stage 0 -> Stage 1 registers ----
  logic        s1_is_d_q, s1_ill_q, s1_spec_q;
  logic [2:0]  s1_rm_q;
  logic [63:0] s1_spec_res_q;
  logic [4:0]  s1_spec_flg_q;
  logic        s1_sp_q, s1_sc_q, s1_pzero_q, s1_cz_q;
  logic signed [12:0] s1_ea_q, s1_eb_q, s1_ec_q;
  logic [52:0] s1_ma_q, s1_mb_q, s1_mc_q;

  always_ff @(posedge clk) begin
    s1_is_d_q     <= s0_is_d;
    s1_ill_q      <= s0_illegal;
    s1_spec_q     <= s0_spec;
    s1_rm_q       <= s0_rm;
    s1_spec_res_q <= s0_spec_res;
    s1_spec_flg_q <= s0_spec_flg;
    s1_sp_q       <= s0_sp;
    s1_sc_q       <= s0_sc;
    s1_pzero_q    <= s0_az || s0_bz;
    s1_cz_q       <= s0_cz;
    s1_ea_q       <= s0_ea;
    s1_eb_q       <= s0_eb;
    s1_ec_q       <= s0_ec;
    s1_ma_q       <= s0_ma;
    s1_mb_q       <= s0_mb;
    s1_mc_q       <= s0_mc;
  end

  // =========================================================================
  // Stage 1a (cycle t+1): 4-way 27x27 partial multiplies & 163-bit addend C alignment
  // =========================================================================
  // Fixed-point accumulator width AW = 163 bits:
  //   prod (106 bits, bit 104 = 2^ep, bit 105 = 2^(ep+1)) is placed at bits [107:2]
  //   when c is shifted relative to prod:
  //     c_top_pos = 106 (represents 2^(ep+2)) .. 160 (represents 2^(ep+56))
  //   Anchor exponent e_top corresponds to MSB bit 162 = 2^(e_top).
  //   Specifically, when c_shift >= 0 (c shifted right relative to top):
  //     bit 162 has weight 2^(ep + 56), so prod[105:0] sits at [107:2] (bit 106 = 2^ep!
  //   Check: prod = ma * mb where ma[52]=2^0, mb[52]=2^0 -> prod[104] = 2^0 * 2^ep = 2^ep,
  //          prod[105] = 2^(ep+1), prod[0] = 2^(ep-104).
  //   So placing prod[105:0] at [107:2] puts:
  //     bit 107 = 2^(ep+1), bit 106 = 2^ep, ..., bit 2 = 2^(ep-104).
  //     Then bit 162 = 2^(ep+56)!
  //   Now where does mc[52:0] (where mc[52] has weight 2^ec) sit?
  //     mc[52] needs to sit at bit pos = 106 + (ec - ep) = 162 - (ep + 56 - ec).
  //     Let rsh_c = (ep + 56) - ec:
  //       - If rsh_c <= 0 (ec >= ep + 56): c dominates prod completely!
  //         Place mc[52:0] at [162:110] (so e_top = ec), prod collapses into sticky bit (unless prod_zero)!
  //       - If 0 < rsh_c < 163: place {mc, 110'd0} >> rsh_c, with shifted-out bits -> c_sticky; e_top = ep + 56.
  //       - If rsh_c >= 163: c collapses into c_sticky (unless cz); e_top = ep + 56.
  localparam int AW = 163;

  // Two parallel Radix-4 Booth + Wallace 3:2 CSA trees in Stage 1a mod 2^106 (NO CPA in Stage 1a!):
  //   Tree 0 (lo): ma_lo[26:0] * mb[52:0]          mod 2^106  -> (s1a_lo_sum, s1a_lo_car) [105:0]
  //   Tree 1 (hi): ma_hi[25:0] * (mb[52:0] << 27)  mod 2^106  -> (s1a_hi_sum, s1a_hi_car) [105:27]
  // Computing both trees directly mod 2^106 guarantees zero spurious carry leakage between partial
  // products when Stage 1b reduces the 4 carry-save rows -> 2 rows (2 CSA levels) + 106b Kogge-Stone CPA.
  logic [105:0]       s1a_lo_sum, s1a_lo_car;
  logic [78:0]        s1a_hi_sum, s1a_hi_car;
  logic               s1a_use_prod;
  logic [AW-1:0]      s1a_c_aligned;
  logic               s1a_p_stk, s1a_c_stk, s1a_eff_sub;
  logic signed [12:0] s1a_e_top;

  function automatic int fma_rows_next(input int n);
    return 2 * (n / 3) + (n % 3);
  endfunction

  function automatic int fma_wallace_levels(input int nc);
    int n, l;
    n = nc;
    l = 0;
    for (int i = 0; i < 32; i++) begin
      if (n > 2) begin
        n = fma_rows_next(n);
        l++;
      end
    end
    return l;
  endfunction

  function automatic logic [105:0] fma_const_fix106(input int nb, input int mw);
    logic [105:0] c;
    c = '0;
    for (int j = 0; j < nb; j++) begin
      if (mw + 2 * j < 106) c = c - (106'd1 << (mw + 2 * j));
    end
    return c;
  endfunction

  for (genvar pm = 0; pm < 2; pm++) begin : g_pm
    // pm=0: multiplier = ma_lo[26:0] (27b), multiplicand = mb[52:0] (53b), pw = 106
    // pm=1: multiplier = ma_hi[25:0] (26b), multiplicand = mb[52:0] (53b), pw = 79 (represents bits [105:27])
    localparam int WB = (pm == 0) ? 27 : 26;
    localparam int PW = (pm == 0) ? 106 : 79;
    logic [WB-1:0] pm_b;
    logic [PW-1:0] pm_sum, pm_car;

    if (pm == 0) begin : g_in0
      assign pm_b = s1_ma_q[26:0];
    end else begin : g_in1
      assign pm_b = s1_ma_q[52:27];
    end

    if (!STRUCT) begin : g_beh
      always_comb begin
        pm_sum = PW'(53'(s1_mb_q)) * PW'(pm_b);
        pm_car = '0;
      end
    end else begin : g_tree
      localparam int EAW = 54;                  // positive signed extension of mb[52:0]
      localparam int EBW = WB + 1;              // positive signed extension of ma slice
      localparam int NB  = (EBW + 1) / 2;       // 14 Radix-4 Booth groups
      localparam int MW  = EAW + 2;             // 56-bit signed width of +/-2*mb
      localparam int NC  = NB + 1;              // 14 Booth rows + 1 const/hot-1 row = 15 rows
      localparam int NL  = fma_wallace_levels(NC);

      localparam logic [PW-1:0] CONST_FIX = PW'(fma_const_fix106(NB, MW));

      logic [PW-1:0] rows [(NL+1)*NC];

      always_comb begin
        logic [EAW-1:0] a_ext;
        logic [EBW+1:0] b_pad;
        logic [MW-1:0]  a1, a2, mag, pp;
        logic [PW-1:0]  s_vec;
        logic [2:0]     win;
        logic           neg;
        int n;

        for (int idx = 0; idx < (NL + 1) * NC; idx++) rows[idx] = '0;
        a_ext = {1'b0, s1_mb_q};
        b_pad = {2'b00, pm_b, 1'b0};
        a1    = {{(MW - EAW){1'b0}}, a_ext};
        a2    = {{(MW - EAW - 1){1'b0}}, a_ext, 1'b0};
        s_vec = '0;

        for (int j = 0; j < NB; j++) begin
          win = b_pad[2*j +: 3];
          unique case (win)
            3'b000, 3'b111: begin neg = 1'b0; mag = '0; end
            3'b001, 3'b010: begin neg = 1'b0; mag = a1; end
            3'b011:         begin neg = 1'b0; mag = a2; end
            3'b100:         begin neg = 1'b1; mag = a2; end
            3'b101, 3'b110: begin neg = 1'b1; mag = a1; end
          endcase
          pp = neg ? ~mag : mag;
          rows[j]    = PW'({~pp[MW-1], pp}) << (2 * j);
          s_vec[2*j] = neg;
        end
        rows[NB] = CONST_FIX | s_vec;

        n = NC;
        for (int l = 0; l < NL; l++) begin
          for (int g = 0; g < n / 3; g++) begin
            rows[(l + 1) * NC + 2 * g]     = rows[l * NC + 3 * g] ^ rows[l * NC + 3 * g + 1] ^
                                             rows[l * NC + 3 * g + 2];
            rows[(l + 1) * NC + 2 * g + 1] = ((rows[l * NC + 3 * g] & rows[l * NC + 3 * g + 1]) |
                                              (rows[l * NC + 3 * g] & rows[l * NC + 3 * g + 2]) |
                                              (rows[l * NC + 3 * g + 1] & rows[l * NC + 3 * g + 2])) << 1;
          end
          for (int k = 0; k < n % 3; k++) begin
            rows[(l + 1) * NC + 2 * (n / 3) + k] = rows[l * NC + 3 * (n / 3) + k];
          end
          n = fma_rows_next(n);
        end
        pm_sum = rows[NL * NC];
        pm_car = rows[NL * NC + 1];
      end
    end

    if (pm == 0) begin : g_out0
      assign s1a_lo_sum = pm_sum;
      assign s1a_lo_car = pm_car;
    end else begin : g_out1
      assign s1a_hi_sum = pm_sum;
      assign s1a_hi_car = pm_car;
    end
  end

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic signed [12:0] ep, rsh_c;

    ep          = s1_ea_q + s1_eb_q;
    rsh_c       = (ep + 13'sd56) - s1_ec_q;
    s1a_eff_sub = s1_sp_q ^ s1_sc_q;

    s1a_p_stk    = 1'b0;
    s1a_c_stk    = 1'b0;
    s1a_use_prod = !s1_pzero_q && (s1_cz_q || (rsh_c > 13'sd0));

    if (s1_cz_q) begin
      // c == 0: result is just prod
      s1a_e_top     = ep + 13'sd56;
      s1a_c_aligned = '0;
    end else if (s1_pzero_q) begin
      // prod == 0: result is just c
      s1a_e_top     = s1_ec_q;
      s1a_c_aligned = {s1_mc_q, 110'd0};
    end else if (rsh_c <= 13'sd0) begin
      // c >= 2^(ep+56): prod is strictly below bit 108, collapses into p_stk
      s1a_e_top     = s1_ec_q;
      s1a_c_aligned = {s1_mc_q, 110'd0};
      s1a_p_stk     = 1'b1;   // prod != 0 since !s1_pzero_q
    end else if (rsh_c >= 13'sd163) begin
      // c is completely below bit 0 of accumulator
      s1a_e_top     = ep + 13'sd56;
      s1a_c_aligned = '0;
      s1a_c_stk     = 1'b1;   // c != 0 since !s1_cz_q
    end else begin
      logic [AW-1:0] c_full, c_mask;
      s1a_e_top     = ep + 13'sd56;
      c_full        = {s1_mc_q, 110'd0};
      s1a_c_aligned = c_full >> rsh_c[7:0];
      c_mask        = (AW'(1) << rsh_c[7:0]) - AW'(1);
      s1a_c_stk     = (c_full & c_mask) != '0;
    end
  end
  /* verilator lint_on LATCH */

  // ---- Stage 1a -> Stage 1b registers ----
  logic               s1b_is_d_q, s1b_ill_q, s1b_spec_q;
  logic [2:0]         s1b_rm_q;
  logic [63:0]        s1b_spec_res_q;
  logic [4:0]         s1b_spec_flg_q;
  logic               s1b_sp_q, s1b_sc_q, s1b_pzero_q, s1b_cz_q;
  logic               s1b_eff_sub_q, s1b_p_stk_q, s1b_c_stk_q, s1b_use_prod_q;
  logic signed [12:0] s1b_e_top_q;
  logic [105:0]       s1b_lo_sum_q, s1b_lo_car_q;
  logic [78:0]        s1b_hi_sum_q, s1b_hi_car_q;
  logic [AW-1:0]      s1b_c_aligned_q;

  always_ff @(posedge clk) begin
    s1b_is_d_q      <= s1_is_d_q;
    s1b_ill_q       <= s1_ill_q;
    s1b_spec_q      <= s1_spec_q;
    s1b_rm_q        <= s1_rm_q;
    s1b_spec_res_q  <= s1_spec_res_q;
    s1b_spec_flg_q  <= s1_spec_flg_q;
    s1b_sp_q        <= s1_sp_q;
    s1b_sc_q        <= s1_sc_q;
    s1b_pzero_q     <= s1_pzero_q;
    s1b_cz_q        <= s1_cz_q;
    s1b_eff_sub_q   <= s1a_eff_sub;
    s1b_p_stk_q     <= s1a_p_stk;
    s1b_c_stk_q     <= s1a_c_stk;
    s1b_use_prod_q  <= s1a_use_prod;
    s1b_e_top_q     <= s1a_e_top;
    s1b_lo_sum_q    <= s1a_lo_sum;
    s1b_lo_car_q    <= s1a_lo_car;
    s1b_hi_sum_q    <= s1a_hi_sum;
    s1b_hi_car_q    <= s1a_hi_car;
    s1b_c_aligned_q <= s1a_c_aligned;
  end

  // =========================================================================
  // Stage 1b (cycle t+2): 106-bit partial-product recombination (4->2 CSA + Kogge-Stone CPA)
  // =========================================================================
  logic [105:0] s1b_prod106;
  if (!STRUCT) begin : g_recomb_beh
    always_comb begin
      logic [105:0] prod_sum;
      prod_sum    = (s1b_lo_sum_q + s1b_lo_car_q)
                  + ({s1b_hi_sum_q, 27'd0} + {s1b_hi_car_q, 27'd0});
      s1b_prod106 = s1b_use_prod_q ? prod_sum : 106'd0;
    end
  end else begin : g_recomb_tree
    localparam int PW106 = 106;
    localparam int KS_LV = 7;                   // ceil(log2(106)) = 7
    logic [PW106-1:0] prod_sum;
    always_comb begin
      logic [PW106-1:0] r0 [4];
      logic [PW106-1:0] r1 [3];
      logic [PW106-1:0] s_fin, c_fin;
      logic [PW106-1:0] gg [KS_LV+1];
      logic [PW106-1:0] pp [KS_LV+1];

      r0[0] = s1b_lo_sum_q;
      r0[1] = s1b_lo_car_q;
      r0[2] = {s1b_hi_sum_q, 27'd0};
      r0[3] = {s1b_hi_car_q, 27'd0};

      // Level 1: 4 -> 3
      r1[0] = r0[0] ^ r0[1] ^ r0[2];
      r1[1] = ((r0[0] & r0[1]) | (r0[0] & r0[2]) | (r0[1] & r0[2])) << 1;
      r1[2] = r0[3];

      // Level 2: 3 -> 2
      s_fin = r1[0] ^ r1[1] ^ r1[2];
      c_fin = ((r1[0] & r1[1]) | (r1[0] & r1[2]) | (r1[1] & r1[2])) << 1;

      // 106-bit Kogge-Stone CPA
      gg[0] = s_fin & c_fin;
      pp[0] = s_fin ^ c_fin;
      for (int l = 0; l < KS_LV; l++) begin
        for (int i = 0; i < PW106; i++) begin
          if (i >= (1 << l)) begin
            gg[l+1][i] = gg[l][i] | (pp[l][i] & gg[l][i - (1 << l)]);
            pp[l+1][i] = pp[l][i] & pp[l][i - (1 << l)];
          end else begin
            gg[l+1][i] = gg[l][i];
            pp[l+1][i] = pp[l][i];
          end
        end
      end
      prod_sum    = pp[0] ^ {gg[KS_LV][PW106-2:0], 1'b0};
      s1b_prod106 = s1b_use_prod_q ? prod_sum : 106'd0;
    end
  end

  // ---- Stage 1b -> Stage 1c registers ----
  logic               s1c_is_d_q, s1c_ill_q, s1c_spec_q;
  logic [2:0]         s1c_rm_q;
  logic [63:0]        s1c_spec_res_q;
  logic [4:0]         s1c_spec_flg_q;
  logic               s1c_sp_q, s1c_sc_q, s1c_pzero_q, s1c_cz_q;
  logic               s1c_eff_sub_q, s1c_p_stk_q, s1c_c_stk_q;
  logic signed [12:0] s1c_e_top_q;
  logic [105:0]       s1c_prod106_q;
  logic [AW-1:0]      s1c_c_aligned_q;

  always_ff @(posedge clk) begin
    s1c_is_d_q      <= s1b_is_d_q;
    s1c_ill_q       <= s1b_ill_q;
    s1c_spec_q      <= s1b_spec_q;
    s1c_rm_q        <= s1b_rm_q;
    s1c_spec_res_q  <= s1b_spec_res_q;
    s1c_spec_flg_q  <= s1b_spec_flg_q;
    s1c_sp_q        <= s1b_sp_q;
    s1c_sc_q        <= s1b_sc_q;
    s1c_pzero_q     <= s1b_pzero_q;
    s1c_cz_q        <= s1b_cz_q;
    s1c_eff_sub_q   <= s1b_eff_sub_q;
    s1c_p_stk_q     <= s1b_p_stk_q;
    s1c_c_stk_q     <= s1b_c_stk_q;
    s1c_e_top_q     <= s1b_e_top_q;
    s1c_prod106_q   <= s1b_prod106;
    s1c_c_aligned_q <= s1b_c_aligned_q;
  end

  // =========================================================================
  // Stage 1c (cycle t+3): 163-bit add / dual-sub & sign / exact_zero
  // =========================================================================
  logic [AW-1:0] s1c_abs_sum;
  logic          s1c_res_sgn, s1c_sticky, s1c_exact_zero;

  always_comb begin
    logic [AW-1:0] p_aligned;
    /* verilator lint_off UNUSEDSIGNAL */  // carry-out / normalisation bits not needed by the result
    logic [AW:0]   sum_add, sub_cp, sub_pc;
    /* verilator lint_on UNUSEDSIGNAL */
    logic          c_gt_p;

    p_aligned = {55'd0, s1c_prod106_q, 2'd0};
    sum_add   = {1'b0, p_aligned} + {1'b0, s1c_c_aligned_q};
    sub_cp    = {1'b0, s1c_c_aligned_q} - {1'b0, p_aligned} - {{AW{1'b0}}, s1c_p_stk_q};
    sub_pc    = {1'b0, p_aligned} - {1'b0, s1c_c_aligned_q} - {{AW{1'b0}}, s1c_c_stk_q};
    c_gt_p    = sub_pc[AW];

    s1c_sticky = s1c_p_stk_q | s1c_c_stk_q;
    if (!s1c_eff_sub_q) begin
      s1c_abs_sum    = sum_add[AW-1:0];
      s1c_res_sgn    = s1c_cz_q ? s1c_sp_q : (s1c_pzero_q ? s1c_sc_q : s1c_sp_q);
      s1c_exact_zero = (s1c_abs_sum == '0) && !s1c_sticky;
    end else begin
      s1c_abs_sum    = c_gt_p ? sub_cp[AW-1:0] : sub_pc[AW-1:0];
      s1c_exact_zero = (s1c_abs_sum == '0) && !s1c_sticky;
      s1c_res_sgn    = s1c_exact_zero ? (s1c_rm_q == 3'd2) : (c_gt_p ? s1c_sc_q : s1c_sp_q);
    end
  end

  // ---- Stage 1c -> Stage 2a registers ----
  logic               s2a_is_d_q, s2a_ill_q, s2a_spec_q;
  logic [2:0]         s2a_rm_q;
  logic [63:0]        s2a_spec_res_q;
  logic [4:0]         s2a_spec_flg_q;
  logic [AW-1:0]      s2a_abs_sum_q;
  logic               s2a_res_sgn_q, s2a_sticky_q, s2a_exact_zero_q;
  logic signed [12:0] s2a_e_top_q;

  always_ff @(posedge clk) begin
    s2a_is_d_q       <= s1c_is_d_q;
    s2a_ill_q        <= s1c_ill_q;
    s2a_spec_q       <= s1c_spec_q;
    s2a_rm_q         <= s1c_rm_q;
    s2a_spec_res_q   <= s1c_spec_res_q;
    s2a_spec_flg_q   <= s1c_spec_flg_q;
    s2a_abs_sum_q    <= s1c_abs_sum;
    s2a_res_sgn_q    <= s1c_res_sgn;
    s2a_sticky_q     <= s1c_sticky;
    s2a_exact_zero_q <= s1c_exact_zero;
    s2a_e_top_q      <= s1c_e_top_q;
  end

  // =========================================================================
  // Stage 2a (cycle t+4): 163-bit CLZ, normalize left-shift & sticky reduction
  // =========================================================================
  logic [53:0]        s2a_norm_top;   // norm[162:109]
  logic               s2a_stk_d, s2a_stk_s;
  logic signed [12:0] s2a_e_unb;

  always_comb begin
    logic [6:0]    lz_hi, lz_mid, lz_lo;
    logic [7:0]    lz;
    logic [AW-1:0] norm;

    lz_hi  = clz64(s2a_abs_sum_q[162:99]);
    lz_mid = clz64(s2a_abs_sum_q[98:35]);
    lz_lo  = clz64({s2a_abs_sum_q[34:0], 29'd0});
    if (lz_hi != 7'd64)       lz = {1'b0, lz_hi};
    else if (lz_mid != 7'd64) lz = 8'd64  + {1'b0, lz_mid};
    else                      lz = 8'd128 + {1'b0, lz_lo};

    norm         = s2a_abs_sum_q << lz;   // norm[162] == 1 when s2a_abs_sum_q != 0
    s2a_e_unb    = s2a_e_top_q - $signed({5'd0, lz});
    s2a_norm_top = norm[162:109];
    s2a_stk_d    = (|norm[108:0]) | s2a_sticky_q;
    s2a_stk_s    = (|norm[137:0]) | s2a_sticky_q;
  end

  // ---- Stage 2a -> Stage 2b registers ----
  logic               s2_is_d_q, s2_ill_q, s2_spec_q;
  logic [2:0]         s2_rm_q;
  logic [63:0]        s2_spec_res_q;
  logic [4:0]         s2_spec_flg_q;
  logic               s2_res_sgn_q, s2_exact_zero_q;
  logic [53:0]        s2_norm_top_q;
  logic               s2_stk_d_q, s2_stk_s_q;
  logic signed [12:0] s2_e_unb_q;

  always_ff @(posedge clk) begin
    s2_is_d_q       <= s2a_is_d_q;
    s2_ill_q        <= s2a_ill_q;
    s2_spec_q       <= s2a_spec_q;
    s2_rm_q         <= s2a_rm_q;
    s2_spec_res_q   <= s2a_spec_res_q;
    s2_spec_flg_q   <= s2a_spec_flg_q;
    s2_res_sgn_q    <= s2a_res_sgn_q;
    s2_exact_zero_q <= s2a_exact_zero_q;
    s2_norm_top_q   <= s2a_norm_top;
    s2_stk_d_q      <= s2a_stk_d;
    s2_stk_s_q      <= s2a_stk_s;
    s2_e_unb_q      <= s2a_e_unb;
  end

  // =========================================================================
  // Stage 2b (cycle t+5): subnormal shift, IEEE-754 round & pack
  // =========================================================================
  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    logic signed [12:0] e_biased;

    result  = 64'd0;
    fflags  = 5'd0;
    illegal = s2_ill_q;

    if (s2_ill_q) begin
      result = 64'd0;
      fflags = 5'd0;
    end else if (s2_spec_q) begin
      result = s2_spec_res_q;
      fflags = s2_spec_flg_q;
    end else if (s2_exact_zero_q) begin
      result = s2_is_d_q ? {s2_res_sgn_q, 63'd0} : fp_nanbox32({s2_res_sgn_q, 31'd0});
      fflags = 5'd0;
    end else if (s2_is_d_q) begin
      // ---- Double precision rounding & packing ----
      // s2_norm_top_q[53]=norm[162]=1, [52:1]=norm[161:110] (52b mantissa), [0]=norm[109]=g
      e_biased = s2_e_unb_q + 13'sd1023;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [52:0] mant_inc;
        logic signed [12:0] e_out;
        g        = s2_norm_top_q[0];
        s        = s2_stk_d_q;
        rinc     = fp_round_inc(s2_rm_q, s2_res_sgn_q, s2_norm_top_q[1], g, s);
        mant_inc = {1'b0, s2_norm_top_q[52:1]} + {52'd0, rinc};
        e_out    = e_biased + {12'd0, mant_inc[52]};
        if (e_out >= 13'sd2047) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (s2_rm_q == 3'd1) || (s2_rm_q == 3'd2 && !s2_res_sgn_q) || (s2_rm_q == 3'd3 && s2_res_sgn_q);
          result         = max_fin ? {s2_res_sgn_q, 11'h7fe, 52'hffff_ffff_ffff_f} : {s2_res_sgn_q, 11'h7ff, 52'd0};
        end else begin
          fflags[FLG_NX] = g | s;
          result         = {s2_res_sgn_q, e_out[10:0], mant_inc[51:0]};
        end
      end else begin
        // Double subnormal / underflow
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */  // carry-out / normalisation bits not needed by the result
        logic [54:0] sig55, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [52:0] mant_inc;
        rsh   = 13'd1 - e_biased;
        // Pack 53-bit significand + 2 low bits (guard + sticky) into 55 bits before right shift
        sig55 = {s2_norm_top_q[53:1], s2_norm_top_q[0], s2_stk_d_q};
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
        rinc       = fp_round_inc(s2_rm_q, s2_res_sgn_q, shifted[2], g, s);
        mant_inc   = {1'b0, shifted[53:2]} + {52'd0, rinc};
        tiny_after = !((e_biased == 13'sd0) && (&s2_norm_top_q[52:1]) &&
                       fp_round_inc(s2_rm_q, s2_res_sgn_q, s2_norm_top_q[1], s2_norm_top_q[0], s2_stk_d_q));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = {s2_res_sgn_q, 10'd0, mant_inc[52], mant_inc[51:0]};
      end
    end else begin
      // ---- Single precision rounding & packing ----
      // s2_norm_top_q[53]=norm[162]=1, [52:30]=norm[161:139] (23b mantissa), [29]=norm[138]=g
      e_biased = s2_e_unb_q + 13'sd127;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [23:0] mant_inc;
        logic signed [12:0] e_out;
        g        = s2_norm_top_q[29];
        s        = s2_stk_s_q;
        rinc     = fp_round_inc(s2_rm_q, s2_res_sgn_q, s2_norm_top_q[30], g, s);
        mant_inc = {1'b0, s2_norm_top_q[52:30]} + {23'd0, rinc};
        e_out    = e_biased + {12'd0, mant_inc[23]};
        if (e_out >= 13'sd255) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (s2_rm_q == 3'd1) || (s2_rm_q == 3'd2 && !s2_res_sgn_q) || (s2_rm_q == 3'd3 && s2_res_sgn_q);
          result         = fp_nanbox32(max_fin ? {s2_res_sgn_q, 8'hfe, 23'h7fffff} : {s2_res_sgn_q, 8'hff, 23'd0});
        end else begin
          fflags[FLG_NX] = g | s;
          result         = fp_nanbox32({s2_res_sgn_q, e_out[7:0], mant_inc[22:0]});
        end
      end else begin
        // Single subnormal / underflow
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */  // carry-out / normalisation bits not needed by the result
        logic [25:0] sig26, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [23:0] mant_inc;
        rsh   = 13'd1 - e_biased;
        sig26 = {s2_norm_top_q[53:30], s2_norm_top_q[29], s2_stk_s_q};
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
        rinc       = fp_round_inc(s2_rm_q, s2_res_sgn_q, shifted[2], g, s);
        mant_inc   = {1'b0, shifted[24:2]} + {23'd0, rinc};
        tiny_after = !((e_biased == 13'sd0) && (&s2_norm_top_q[52:30]) &&
                       fp_round_inc(s2_rm_q, s2_res_sgn_q, s2_norm_top_q[30], s2_norm_top_q[29], s2_stk_s_q));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = fp_nanbox32({s2_res_sgn_q, 7'd0, mant_inc[23], mant_inc[22:0]});
      end
    end
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
