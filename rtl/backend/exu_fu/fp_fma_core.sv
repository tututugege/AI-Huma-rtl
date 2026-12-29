// Ref: back-end/Exu/include/Fu.h  FuKind::FMA (operation class); arithmetic checked against SoftFloat.
// Synthesizable 6-stage pipelined 1-CPA fused RV64FD FMA core with parallel Schmookler-Nowka LZA:
//   fmadd / fmsub / fnmsub / fnmadd / fadd / fsub / fmul (single & double precision).
// Latency = 6 cycles (accept at t, result valid at t+5, matching FP_FMA_LAT = 6).
// Pipeline:
//   S0 (t)   : decode, special cases, unpack & subnormal norm.
//   S1 (t+1) : Radix-4 Booth (27 positive-extended rows) + 5 Wallace CSA levels (27->4 rows, 108b)
//              || addend C 163-bit alignment right-shift & sticky collection.
//   S2 (t+2) : remaining 2 Wallace levels + constant -(K<<2) + final 4:2 CSA folding C (or ~C)
//              into a single 164-bit (sum, carry) pair.
//   S3 (t+3) : SINGLE 164-bit dual-output Kogge-Stone CPA (sum0 = A+B, sum1 = A+B+1) + sign/abs mux
//              || Schmookler-Nowka LZA + clz163.
//   S4 (t+4) : normalize left-shift + 0/+1 LZA correction + sticky OR + exact_zero.
//   S5 (t+5) : subnormal right-shift, IEEE-754 round, OF/UF/tininess-after-rounding, pack & fflags.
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

  localparam int AW  = 163;
  localparam int CW  = AW + 1;    // 164 bits (signed two's complement sum)
  localparam int PMW = 108;       // exact unsigned sum width of 27 positive-extended Booth rows + s_vec
  // K = sum_{j=0..26} 2^(55 + 2*j) = 0xaaaaaaaaaaaaa80000000000000
  localparam logic [CW-1:0] NEG_K2 = 164'd0 - {54'd0, 108'haaaaaaaaaaaaa80000000000000, 2'b00};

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

    if (is_zero || is_inf || is_nan) begin
      e_unb = 13'sd0;
      sig   = 53'd0;
    end else if (e_zero) begin
      logic [6:0]  lz;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [63:0] norm64;
      /* verilator lint_on UNUSEDSIGNAL */
      lz     = clz64({m_raw, 12'd0});
      norm64 = {m_raw, 12'd0} << lz[5:0];
      sig    = norm64[63:11];
      e_unb  = (is_d ? -13'sd1023 : -13'sd127) - $signed({6'd0, lz});
    end else begin
      sig   = {1'b1, m_raw};
      e_unb = $signed({2'd0, e_raw}) - (is_d ? 13'sd1023 : 13'sd127);
    end
  endtask

  /* verilator lint_off LATCH */
  always_comb begin
    logic        is_fma_op, is_add, is_sub, is_mul;
    logic        neg_a, neg_c;
    logic [63:0] raw_a, raw_b, raw_c;
    logic        az, ai, an, asn, bz, bi, bn, bsn, cz, ci, cn, csn;
    logic        sp, prod_zero, prod_inf, inv_mul, inv_add;

    op5     = imm[16:12];
    funct7  = imm[11:5];
    fmt     = funct7[1:0];
    funct5  = funct7[6:2];
    s0_is_d = (fmt == 2'd1);
    s0_rm   = fp_resolve_rm(func3, frm);

    is_fma_op = (op5 >= 5'h10 && op5 <= 5'h13);
    is_add    = (op5 == 5'h14) && (funct5 == 5'h00);
    is_sub    = (op5 == 5'h14) && (funct5 == 5'h01);
    is_mul    = (op5 == 5'h14) && (funct5 == 5'h02);

    s0_illegal = (fmt > 2'd1) || !fp_rm_valid(s0_rm) || !(is_fma_op || is_add || is_sub || is_mul);

    neg_a = (op5 == 5'h12) || (op5 == 5'h13);
    neg_c = (op5 == 5'h11) || (op5 == 5'h13) || is_sub;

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
    if (is_mul) s0_sc = sp;

    s0_sp = sp;
    s0_az = az;
    s0_bz = bz;
    s0_cz = cz;

    prod_zero = az || bz;
    prod_inf  = (ai && !bz && !bn) || (bi && !az && !an);
    inv_mul   = (az && bi) || (bz && ai);
    inv_add   = prod_inf && ci && (sp != s0_sc);

    s0_spec     = 1'b0;
    s0_spec_res = 64'd0;
    s0_spec_flg = 5'd0;

    if (an || bn || cn || inv_mul || inv_add) begin
      s0_spec             = 1'b1;
      s0_spec_res         = s0_is_d ? CANON_NAN64 : fp_nanbox32(CANON_NAN32);
      s0_spec_flg[FLG_NV] = asn || bsn || csn || inv_mul || inv_add;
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

  // ---- S0 -> S1 registers ----
  logic               s1_is_d_q, s1_ill_q, s1_spec_q;
  logic [2:0]         s1_rm_q;
  logic [63:0]        s1_spec_res_q;
  logic [4:0]         s1_spec_flg_q;
  logic               s1_sp_q, s1_sc_q, s1_pzero_q, s1_cz_q;
  logic signed [12:0] s1_ea_q, s1_eb_q, s1_ec_q;
  logic [52:0]        s1_ma_q, s1_mb_q, s1_mc_q;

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
  // Stage 1 (cycle t+1): Radix-4 Booth + 4 Wallace CSA levels (28->6 rows)
  //                      || Addend C 163-bit right-shift alignment & sticky
  // =========================================================================
  logic [PMW-1:0]     s1_w_out [6];
  logic               s1_use_prod, s1_eff_sub, s1_p_stk, s1_c_stk;
  logic [AW-1:0]      s1_c_aligned;
  logic signed [12:0] s1_e_top;

  if (!STRUCT) begin : g_booth_beh
    always_comb begin
      logic [PMW-1:0] prod_exact;
      prod_exact  = PMW'(53'(s1_ma_q)) * PMW'(53'(s1_mb_q));
      // Offset by +K so S2's subtraction of K<<2 produces exact prod
      s1_w_out[0] = prod_exact;
      s1_w_out[1] = 108'haaaaaaaaaaaaa80000000000000;
      s1_w_out[2] = '0;
      s1_w_out[3] = '0;
      s1_w_out[4] = '0;
      s1_w_out[5] = '0;
    end
  end else begin : g_booth_tree
    // 27 Radix-4 Booth positive-extended 56b rows + 1 hot-1 s_vec row = 28 rows
    // 4 levels of 3:2 CSA: 28 -> 19 -> 13 -> 9 -> 6 rows (balanced S1 vs S2!)
    localparam int NB = 27;
    localparam int NC = NB + 1;
    localparam int NL = 4;

    function automatic int next_rows(input int n);
      return 2 * (n / 3) + (n % 3);
    endfunction

    always_comb begin
      logic [PMW-1:0] rows [(NL+1)*NC];
      logic [55:0]    a1, a2, mag, pp;
      logic [55:0]    b_pad;
      logic [PMW-1:0] s_vec;
      logic [2:0]     win;
      logic           neg;
      int             n;

      for (int idx = 0; idx < (NL + 1) * NC; idx++) rows[idx] = '0;

      a1    = {3'd0, s1_ma_q};
      a2    = {2'd0, s1_ma_q, 1'b0};
      b_pad = {2'b00, s1_mb_q, 1'b0};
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
        rows[j]    = PMW'({~pp[55], pp[54:0]}) << (2 * j);
        s_vec[2*j] = neg;
      end
      rows[NB] = s_vec;

      n = NC;
      for (int l = 0; l < NL; l++) begin
        for (int g = 0; g < n / 3; g++) begin
          logic [PMW-1:0] x0, x1, x2;
          x0 = rows[l * NC + 3 * g];
          x1 = rows[l * NC + 3 * g + 1];
          x2 = rows[l * NC + 3 * g + 2];
          rows[(l + 1) * NC + 2 * g]     = x0 ^ x1 ^ x2;
          rows[(l + 1) * NC + 2 * g + 1] = ((x0 & x1) | (x0 & x2) | (x1 & x2)) << 1;
        end
        for (int k = 0; k < n % 3; k++) begin
          rows[(l + 1) * NC + 2 * (n / 3) + k] = rows[l * NC + 3 * (n / 3) + k];
        end
        n = next_rows(n);
      end

      for (int r = 0; r < 6; r++) s1_w_out[r] = rows[NL * NC + r];
    end
  end

  /* verilator lint_off LATCH */
  always_comb begin
    /* verilator lint_off UNUSEDSIGNAL */
    logic signed [12:0] ep, rsh_c, rsh_m110;
    /* verilator lint_on UNUSEDSIGNAL */

    ep           = s1_ea_q + s1_eb_q;
    rsh_c        = (ep + 13'sd56) - s1_ec_q;
    rsh_m110     = (ep - 13'sd54) - s1_ec_q; // == rsh_c - 110 (in parallel with rsh_c)
    s1_eff_sub   = s1_sp_q ^ s1_sc_q;
    s1_p_stk     = 1'b0;
    s1_c_stk     = 1'b0;
    s1_use_prod  = !s1_pzero_q && (s1_cz_q || (rsh_c > 13'sd0));

    if (s1_cz_q) begin
      s1_e_top     = ep + 13'sd56;
      s1_c_aligned = '0;
    end else if (s1_pzero_q) begin
      s1_e_top     = s1_ec_q;
      s1_c_aligned = {s1_mc_q, 110'd0};
    end else if (rsh_c <= 13'sd0) begin
      s1_e_top     = s1_ec_q;
      s1_c_aligned = {s1_mc_q, 110'd0};
      s1_p_stk     = 1'b1;
    end else if (rsh_c >= 13'sd163) begin
      s1_e_top     = ep + 13'sd56;
      s1_c_aligned = '0;
      s1_c_stk     = 1'b1;
    end else begin
      logic [AW-1:0] c_full;
      logic [52:0]   c_stk_bits;
      s1_e_top     = ep + 13'sd56;
      c_full       = {s1_mc_q, 110'd0};
      s1_c_aligned = c_full >> rsh_c[7:0];
      // Bottom 110 bits of c_full are 0: sticky iff s1_mc_q[b] && (rsh_c > 110 + b)
      for (int b = 0; b < 53; b++) begin
        c_stk_bits[b] = s1_mc_q[b] && !rsh_m110[12] && (rsh_m110[5:0] > 6'(b));
      end
      s1_c_stk     = |c_stk_bits;
    end
  end
  /* verilator lint_on LATCH */

  // ---- S1 -> S2 registers ----
  logic               s2_is_d_q, s2_ill_q, s2_spec_q;
  logic [2:0]         s2_rm_q;
  logic [63:0]        s2_spec_res_q;
  logic [4:0]         s2_spec_flg_q;
  logic               s2_sp_q, s2_sc_q;
  logic               s2_eff_sub_q, s2_p_stk_q, s2_c_stk_q, s2_use_prod_q;
  logic signed [12:0] s2_e_top_q;
  logic [PMW-1:0]     s2_w_q [6];
  logic [AW-1:0]      s2_c_aligned_q;

  always_ff @(posedge clk) begin
    s2_is_d_q      <= s1_is_d_q;
    s2_ill_q       <= s1_ill_q;
    s2_spec_q      <= s1_spec_q;
    s2_rm_q        <= s1_rm_q;
    s2_spec_res_q  <= s1_spec_res_q;
    s2_spec_flg_q  <= s1_spec_flg_q;
    s2_sp_q        <= s1_sp_q;
    s2_sc_q        <= s1_sc_q;
    s2_eff_sub_q   <= s1_eff_sub;
    s2_p_stk_q     <= s1_p_stk;
    s2_c_stk_q     <= s1_c_stk;
    s2_use_prod_q  <= s1_use_prod;
    s2_e_top_q     <= s1_e_top;
    for (int r = 0; r < 6; r++) s2_w_q[r] <= s1_w_out[r];
    s2_c_aligned_q <= s1_c_aligned;
  end

  // =========================================================================
  // Stage 2 (cycle t+2): Remaining 3 Wallace levels (6->4->3->2) + final 4:2 CSA
  //                      folding -(K<<2) and C (or ~C) into single (sum, car)
  // =========================================================================
  logic [CW-1:0] s2_cs_sum, s2_cs_car;
  logic          s2_neg_c;

  always_comb begin
    logic [PMW-1:0] w0, w1, w2, w3;
    logic [PMW-1:0] m0, m1, m2;
    logic [PMW-1:0] p_sum, p_car;
    logic [CW-1:0]  p_s_ext, p_c_ext, k_ext, c_ext;
    logic [CW-1:0]  t0, t1;

    s2_cs_sum = '0;
    s2_cs_car = '0;
    p_s_ext   = '0;
    p_c_ext   = '0;
    k_ext     = '0;
    c_ext     = '0;
    t0        = '0;
    t1        = '0;

    // 6 -> 4 (108b, moved 1 level from S1 to balance S1/S2)
    w0 = s2_w_q[0] ^ s2_w_q[1] ^ s2_w_q[2];
    w1 = ((s2_w_q[0] & s2_w_q[1]) | (s2_w_q[0] & s2_w_q[2]) | (s2_w_q[1] & s2_w_q[2])) << 1;
    w2 = s2_w_q[3] ^ s2_w_q[4] ^ s2_w_q[5];
    w3 = ((s2_w_q[3] & s2_w_q[4]) | (s2_w_q[3] & s2_w_q[5]) | (s2_w_q[4] & s2_w_q[5])) << 1;

    // 4 -> 3 (108b)
    m0 = w0 ^ w1 ^ w2;
    m1 = ((w0 & w1) | (w0 & w2) | (w1 & w2)) << 1;
    m2 = w3;

    // 3 -> 2 (108b)
    p_sum = m0 ^ m1 ^ m2;
    p_car = ((m0 & m1) | (m0 & m2) | (m1 & m2)) << 1;

    s2_neg_c = s2_eff_sub_q && s2_use_prod_q;

    if (!s2_use_prod_q) begin
      // C dominates (either prod==0 or rsh_c <= 0)
      s2_cs_sum = {1'b0, s2_c_aligned_q};
      s2_cs_car = (s2_eff_sub_q && s2_p_stk_q) ? {CW{1'b1}} : '0; // -1 if subtracting tiny prod
    end else begin
      p_s_ext = {{(CW-PMW-2){1'b0}}, p_sum, 2'b00};
      p_c_ext = {{(CW-PMW-2){1'b0}}, p_car, 2'b00};
      k_ext   = NEG_K2;
      c_ext   = s2_neg_c ? ~{1'b0, s2_c_aligned_q} : {1'b0, s2_c_aligned_q};

      // Final 4:2 CSA (2 levels of 3:2 CSA in 164 bits)
      t0 = p_s_ext ^ p_c_ext ^ k_ext;
      t1 = ((p_s_ext & p_c_ext) | (p_s_ext & k_ext) | (p_c_ext & k_ext)) << 1;

      s2_cs_sum = t0 ^ t1 ^ c_ext;
      s2_cs_car = ((t0 & t1) | (t0 & c_ext) | (t1 & c_ext)) << 1;
    end
  end

  // ---- S2 -> S3 registers ----
  logic               s3_is_d_q, s3_ill_q, s3_spec_q;
  logic [2:0]         s3_rm_q;
  logic [63:0]        s3_spec_res_q;
  logic [4:0]         s3_spec_flg_q;
  logic               s3_sp_q, s3_sc_q;
  logic               s3_neg_c_q, s3_use_prod_q, s3_p_stk_q, s3_c_stk_q;
  logic signed [12:0] s3_e_top_q;
  logic [CW-1:0]      s3_sum_q, s3_car_q;

  always_ff @(posedge clk) begin
    s3_is_d_q     <= s2_is_d_q;
    s3_ill_q      <= s2_ill_q;
    s3_spec_q     <= s2_spec_q;
    s3_rm_q       <= s2_rm_q;
    s3_spec_res_q <= s2_spec_res_q;
    s3_spec_flg_q <= s2_spec_flg_q;
    s3_sp_q       <= s2_sp_q;
    s3_sc_q       <= s2_sc_q;
    s3_neg_c_q    <= s2_neg_c;
    s3_use_prod_q <= s2_use_prod_q;
    s3_p_stk_q    <= s2_p_stk_q;
    s3_c_stk_q    <= s2_c_stk_q;
    s3_e_top_q    <= s2_e_top_q;
    s3_sum_q      <= s2_cs_sum;
    s3_car_q      <= s2_cs_car;
  end

  // =========================================================================
  // Stage 3 (cycle t+3): SINGLE 164-bit dual-output Kogge-Stone CPA (sum0, sum1)
  //                      || Schmookler-Nowka LZA + clz163
  // =========================================================================
  logic [AW-1:0] s3_abs_sum;
  logic          s3_res_sgn_pre, s3_sticky;
  logic [7:0]    s3_lz_lza;

  /* verilator lint_off LATCH */  // block-local temporaries, each read only on the path that assigns it: no latch
  always_comb begin
    localparam int KS_LV = 8; // ceil(log2(164)) = 8
    logic [CW-1:0] gg [KS_LV+1];
    logic [CW-1:0] pp [KS_LV+1];
    logic [CW-1:0] sum0, sum1;
    logic [CW-1:0] c0, c1;

    // Single 164-bit Kogge-Stone prefix tree producing both sum0 = A+B and sum1 = A+B+1
    gg[0] = s3_sum_q & s3_car_q;
    pp[0] = s3_sum_q ^ s3_car_q;
    for (int l = 0; l < KS_LV; l++) begin
      for (int i = 0; i < CW; i++) begin
        if (i >= (1 << l)) begin
          gg[l+1][i] = gg[l][i] | (pp[l][i] & gg[l][i - (1 << l)]);
          pp[l+1][i] = pp[l][i] & pp[l][i - (1 << l)];
        end else begin
          gg[l+1][i] = gg[l][i];
          pp[l+1][i] = pp[l][i];
        end
      end
    end

    c0   = {gg[KS_LV][CW-2:0], 1'b0};
    c1   = {gg[KS_LV][CW-2:0] | pp[KS_LV][CW-2:0], 1'b1};
    sum0 = pp[0] ^ c0;
    sum1 = pp[0] ^ c1;

    s3_sticky = s3_p_stk_q | s3_c_stk_q;

    if (!s3_neg_c_q) begin
      // Either !eff_sub, or C dominates (pzero or rsh_c <= 0)
      s3_abs_sum     = sum0[AW-1:0];
      s3_res_sgn_pre = s3_use_prod_q ? s3_sp_q : s3_sc_q;
    end else if (s3_c_stk_q) begin
      // diff = p - c - 1 = sum0; if negative, exact magnitude is ~sum0
      s3_abs_sum     = sum0[CW-1] ? ~sum0[AW-1:0] : sum0[AW-1:0];
      s3_res_sgn_pre = sum0[CW-1] ? s3_sc_q       : s3_sp_q;
    end else begin
      // diff = p - c = sum1; if negative, -(sum1) = ~(A+B+1)+1 = ~sum0 (NO second adder!)
      s3_abs_sum     = sum1[CW-1] ? ~sum0[AW-1:0] : sum1[AW-1:0];
      s3_res_sgn_pre = sum1[CW-1] ? s3_sc_q       : s3_sp_q;
    end
  end
  /* verilator lint_on LATCH */

  // Parallel Schmookler-Nowka LZA directly on registered (s3_sum_q, s3_car_q)
  always_comb begin
    logic [CW-1:0] lza_t, lza_g, lza_z;
    logic [AW-1:0] f_vec;
    logic [6:0]    lz_hi, lz_mid, lz_lo;
    logic [7:0]    lz_raw;

    lza_t = s3_sum_q ^ s3_car_q;
    lza_g = s3_sum_q & s3_car_q;
    lza_z = ~s3_sum_q & ~s3_car_q;

    for (int i = 0; i < AW; i++) begin
      logic t_hi, g_lo, z_lo;
      t_hi = lza_t[i+1];
      g_lo = (i > 0) ? lza_g[i-1] : 1'b0;
      z_lo = (i > 0) ? lza_z[i-1] : 1'b1;
      f_vec[i] = (t_hi  & ((lza_g[i] & ~z_lo) | (lza_z[i] & ~g_lo))) |
                 (~t_hi & ((lza_g[i] & ~g_lo) | (lza_z[i] & ~z_lo)));
    end

    lz_hi  = clz64(f_vec[162:99]);
    lz_mid = clz64(f_vec[98:35]);
    lz_lo  = clz64({f_vec[34:0], 29'd0});
    if (lz_hi != 7'd64)       lz_raw = {1'b0, lz_hi};
    else if (lz_mid != 7'd64) lz_raw = 8'd64  + {1'b0, lz_mid};
    else                      lz_raw = 8'd128 + {1'b0, lz_lo};

    s3_lz_lza = (lz_raw >= 8'd163) ? 8'd162 : lz_raw;
  end

  // ---- S3 -> S4 registers ----
  logic               s4_is_d_q, s4_ill_q, s4_spec_q;
  logic [2:0]         s4_rm_q;
  logic [63:0]        s4_spec_res_q;
  logic [4:0]         s4_spec_flg_q;
  logic [AW-1:0]      s4_abs_sum_q;
  logic               s4_res_sgn_pre_q, s4_sticky_q;
  logic [7:0]         s4_lz_lza_q;
  logic signed [12:0] s4_e_top_q;

  always_ff @(posedge clk) begin
    s4_is_d_q        <= s3_is_d_q;
    s4_ill_q         <= s3_ill_q;
    s4_spec_q        <= s3_spec_q;
    s4_rm_q          <= s3_rm_q;
    s4_spec_res_q    <= s3_spec_res_q;
    s4_spec_flg_q    <= s3_spec_flg_q;
    s4_abs_sum_q     <= s3_abs_sum;
    s4_res_sgn_pre_q <= s3_res_sgn_pre;
    s4_sticky_q      <= s3_sticky;
    s4_lz_lza_q      <= s3_lz_lza;
    s4_e_top_q       <= s3_e_top_q;
  end

  // =========================================================================
  // Stage 4 (cycle t+4): Normalize left-shift + 0/+1 LZA correction + sticky
  // =========================================================================
  logic [53:0]        s4_norm_top;
  logic               s4_stk_d, s4_stk_s, s4_res_sgn, s4_exact_zero;
  logic signed [12:0] s4_e_unb;

  always_comb begin
    logic [7:0]    lz_eff, lz_final;
    logic [AW-1:0] norm_pre, norm;
    logic          corr1;

    // If MSB is already 1 (no cancellation or signed wrap from negative sum), shift is 0
    lz_eff   = s4_abs_sum_q[AW-1] ? 8'd0 : s4_lz_lza_q;
    norm_pre = s4_abs_sum_q << lz_eff;
    // Schmookler-Nowka LZA error is strictly in {0, +1}: shift 1 more left if MSB is 0
    corr1    = !norm_pre[AW-1] && (lz_eff != 8'd162);
    norm     = corr1 ? {norm_pre[AW-2:0], 1'b0} : norm_pre;
    lz_final = lz_eff + {7'd0, corr1};

    s4_exact_zero = (s4_abs_sum_q == '0) && !s4_sticky_q;
    s4_res_sgn    = s4_exact_zero ? (s4_rm_q == 3'd2) : s4_res_sgn_pre_q;
    s4_e_unb      = s4_e_top_q - $signed({5'd0, lz_final});
    s4_norm_top   = norm[162:109];
    s4_stk_d      = (|norm[108:0]) | s4_sticky_q;
    s4_stk_s      = (|norm[137:0]) | s4_sticky_q;
  end

  // ---- S4 -> S5 registers ----
  logic               s5_is_d_q, s5_ill_q, s5_spec_q;
  logic [2:0]         s5_rm_q;
  logic [63:0]        s5_spec_res_q;
  logic [4:0]         s5_spec_flg_q;
  logic               s5_res_sgn_q, s5_exact_zero_q;
  logic [53:0]        s5_norm_top_q;
  logic               s5_stk_d_q, s5_stk_s_q;
  logic signed [12:0] s5_e_unb_q;

  always_ff @(posedge clk) begin
    s5_is_d_q       <= s4_is_d_q;
    s5_ill_q        <= s4_ill_q;
    s5_spec_q       <= s4_spec_q;
    s5_rm_q         <= s4_rm_q;
    s5_spec_res_q   <= s4_spec_res_q;
    s5_spec_flg_q   <= s4_spec_flg_q;
    s5_res_sgn_q    <= s4_res_sgn;
    s5_exact_zero_q <= s4_exact_zero;
    s5_norm_top_q   <= s4_norm_top;
    s5_stk_d_q      <= s4_stk_d;
    s5_stk_s_q      <= s4_stk_s;
    s5_e_unb_q      <= s4_e_unb;
  end

  // =========================================================================
  // Stage 5 (cycle t+5): subnormal shift, IEEE-754 round & pack
  // =========================================================================
  /* verilator lint_off LATCH */
  always_comb begin
    logic signed [12:0] e_biased;

    result  = 64'd0;
    fflags  = 5'd0;
    illegal = s5_ill_q;

    if (s5_ill_q) begin
      result = 64'd0;
      fflags = 5'd0;
    end else if (s5_spec_q) begin
      result = s5_spec_res_q;
      fflags = s5_spec_flg_q;
    end else if (s5_exact_zero_q) begin
      result = s5_is_d_q ? {s5_res_sgn_q, 63'd0} : fp_nanbox32({s5_res_sgn_q, 31'd0});
      fflags = 5'd0;
    end else if (s5_is_d_q) begin
      logic signed [12:0] e_biased_p1;
      e_biased    = s5_e_unb_q + 13'sd1023;
      e_biased_p1 = s5_e_unb_q + 13'sd1024;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [52:0] mant_p1, mant_inc;
        logic signed [12:0] e_out;
        mant_p1  = {1'b0, s5_norm_top_q[52:1]} + 53'd1;
        g        = s5_norm_top_q[0];
        s        = s5_stk_d_q;
        rinc     = fp_round_inc(s5_rm_q, s5_res_sgn_q, s5_norm_top_q[1], g, s);
        mant_inc = rinc ? mant_p1 : {1'b0, s5_norm_top_q[52:1]};
        e_out    = mant_inc[52] ? e_biased_p1 : e_biased;
        if (e_out >= 13'sd2047) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (s5_rm_q == 3'd1) || (s5_rm_q == 3'd2 && !s5_res_sgn_q) || (s5_rm_q == 3'd3 && s5_res_sgn_q);
          result         = max_fin ? {s5_res_sgn_q, 11'h7fe, 52'hffff_ffff_ffff_f} : {s5_res_sgn_q, 11'h7ff, 52'd0};
        end else begin
          fflags[FLG_NX] = g | s;
          result         = {s5_res_sgn_q, e_out[10:0], mant_inc[51:0]};
        end
      end else begin
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [54:0] sig55, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [52:0] shifted_p1, mant_inc;
        // Fold rsh = 1 - (s5_e_unb_q + 1023) = -1022 - s5_e_unb_q, thermometer mask & parallel shifted+1
        rsh   = 13'(-13'sd1022 - s5_e_unb_q);
        sig55 = {s5_norm_top_q[53:1], s5_norm_top_q[0], s5_stk_d_q};
        for (int b = 0; b < 55; b++) smask[b] = (rsh[5:0] > 6'(b));
        if (rsh >= 13'd55) begin
          shifted    = 55'd0;
          shifted_p1 = 53'd1;
          g          = 1'b0;
          s          = 1'b1;
        end else begin
          shifted    = sig55 >> rsh[5:0];
          shifted_p1 = {1'b0, shifted[53:2]} + 53'd1;
          lost       = (sig55 & smask) != 55'd0;
          g          = shifted[1];
          s          = shifted[0] | lost;
        end
        rinc       = fp_round_inc(s5_rm_q, s5_res_sgn_q, shifted[2], g, s);
        mant_inc   = rinc ? shifted_p1 : {1'b0, shifted[53:2]};
        tiny_after = !((e_biased == 13'sd0) && (&s5_norm_top_q[52:1]) &&
                       fp_round_inc(s5_rm_q, s5_res_sgn_q, s5_norm_top_q[1], s5_norm_top_q[0], s5_stk_d_q));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = {s5_res_sgn_q, 10'd0, mant_inc[52], mant_inc[51:0]};
      end
    end else begin
      logic signed [12:0] e_biased_p1;
      e_biased    = s5_e_unb_q + 13'sd127;
      e_biased_p1 = s5_e_unb_q + 13'sd128;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [23:0] mant_p1, mant_inc;
        logic signed [12:0] e_out;
        mant_p1  = {1'b0, s5_norm_top_q[52:30]} + 24'd1;
        g        = s5_norm_top_q[29];
        s        = s5_stk_s_q;
        rinc     = fp_round_inc(s5_rm_q, s5_res_sgn_q, s5_norm_top_q[30], g, s);
        mant_inc = rinc ? mant_p1 : {1'b0, s5_norm_top_q[52:30]};
        e_out    = mant_inc[23] ? e_biased_p1 : e_biased;
        if (e_out >= 13'sd255) begin
          logic max_fin;
          fflags[FLG_OF] = 1'b1;
          fflags[FLG_NX] = 1'b1;
          max_fin        = (s5_rm_q == 3'd1) || (s5_rm_q == 3'd2 && !s5_res_sgn_q) || (s5_rm_q == 3'd3 && s5_res_sgn_q);
          result         = fp_nanbox32(max_fin ? {s5_res_sgn_q, 8'hfe, 23'h7fffff} : {s5_res_sgn_q, 8'hff, 23'd0});
        end else begin
          fflags[FLG_NX] = g | s;
          result         = fp_nanbox32({s5_res_sgn_q, e_out[7:0], mant_inc[22:0]});
        end
      end else begin
        logic [12:0] rsh;
        /* verilator lint_off UNUSEDSIGNAL */
        logic [25:0] sig26, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost, g, s, rinc, tiny_after;
        logic [23:0] shifted_p1, mant_inc;
        rsh   = 13'(-13'sd126 - s5_e_unb_q);
        sig26 = {s5_norm_top_q[53:30], s5_norm_top_q[29], s5_stk_s_q};
        for (int b = 0; b < 26; b++) smask[b] = (rsh[4:0] > 5'(b));
        if (rsh >= 13'd26) begin
          shifted    = 26'd0;
          shifted_p1 = 24'd1;
          g          = 1'b0;
          s          = 1'b1;
        end else begin
          shifted    = sig26 >> rsh[4:0];
          shifted_p1 = {1'b0, shifted[24:2]} + 24'd1;
          lost       = (sig26 & smask) != 26'd0;
          g          = shifted[1];
          s          = shifted[0] | lost;
        end
        rinc       = fp_round_inc(s5_rm_q, s5_res_sgn_q, shifted[2], g, s);
        mant_inc   = rinc ? shifted_p1 : {1'b0, shifted[24:2]};
        tiny_after = !((e_biased == 13'sd0) && (&s5_norm_top_q[52:30]) &&
                       fp_round_inc(s5_rm_q, s5_res_sgn_q, s5_norm_top_q[30], s5_norm_top_q[29], s5_stk_s_q));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = fp_nanbox32({s5_res_sgn_q, 7'd0, mant_inc[23], mant_inc[22:0]});
      end
    end
  end
  /* verilator lint_on LATCH */

endmodule
`default_nettype wire
