// Ref: back-end/Exu/include/Fu.h  FuKind::FDIV (operation class); arithmetic checked against SoftFloat.
// Synthesizable Radix-4 SRT (2 bits/cycle) RV64FD FDIV & FSQRT core:
//   fdiv.s (16 cyc), fsqrt.s (13 cyc), fdiv.d (31 cyc), fsqrt.d (27 cyc).
// S0 (accept): decode, special cases, parallel clz64 & unbiased exp.
// S1a (1st run): pure-FF subnormal shift + FDIV ma<mb / FSQRT 6-bit rounded s_top compare.
// S1b (2nd run): pure-FF align / FSQRT s_top^2 subtract & shift.
// Run loop: unified Carry-Save (w_s, w_c) -> 8-bit CPA -> QDS table -> 5:1 mux (~X + hot-1 cin!)
//           -> 3:2 CSA -> on-the-fly (Q, QM). ZERO carry-propagate adders/negators in inner loop!
// Output: single final Kogge-Stone CPA for w_final sign fix-up (if w_final < 0: Q <- QM) & IEEE rounding.
// Bit-exact against Berkeley SoftFloat (verified by scripts/fp_synth_check.sh).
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

  // Unified Radix-4 SRT QDS thresholds (t=5 -> step=1/32, cs_err=2*step, sqrt_eps=1/128)
  // Valid for BOTH division (d in [0.5, 1.0)) and sqrt (j >= 4, 6-bit rounded init).
  function automatic logic signed [2:0] srt4_qds(input logic signed [7:0] w_hat, input logic [2:0] idx);
    logic signed [7:0] mm1, m0, m1, m2;
    unique case (idx)
      3'd0: begin mm1 = -8'sd26; m0 = -8'sd9;  m1 = 8'sd8;  m2 = 8'sd25; end
      3'd1: begin mm1 = -8'sd29; m0 = -8'sd10; m1 = 8'sd8;  m2 = 8'sd27; end
      3'd2: begin mm1 = -8'sd32; m0 = -8'sd11; m1 = 8'sd10; m2 = 8'sd30; end
      3'd3: begin mm1 = -8'sd35; m0 = -8'sd12; m1 = 8'sd11; m2 = 8'sd34; end
      3'd4: begin mm1 = -8'sd38; m0 = -8'sd13; m1 = 8'sd11; m2 = 8'sd36; end
      3'd5: begin mm1 = -8'sd41; m0 = -8'sd14; m1 = 8'sd13; m2 = 8'sd39; end
      3'd6: begin mm1 = -8'sd44; m0 = -8'sd15; m1 = 8'sd14; m2 = 8'sd43; end
      3'd7: begin mm1 = -8'sd47; m0 = -8'sd16; m1 = 8'sd14; m2 = 8'sd45; end
    endcase
    if (w_hat >= m2)       return 3'sd2;
    else if (w_hat >= m1)  return 3'sd1;
    else if (w_hat >= m0)  return 3'sd0;
    else if (w_hat >= mm1) return -3'sd1;
    else                   return -3'sd2;
  endfunction

  // 63-bit Kogge-Stone sign-bit tree: computes (a + b)[62] only (bits 61:0 unneeded; rem_nz uses CS zero detector)
  function automatic logic ks_sign63(input logic [62:0] a, input logic [62:0] b);
    localparam int LV = 6; // ceil(log2(62)) = 6
    logic [61:0] gg [LV+1];
    logic [61:0] pp [LV+1];
    gg[0] = a[61:0] & b[61:0];
    pp[0] = a[61:0] ^ b[61:0];
    for (int l = 0; l < LV; l++) begin
      for (int i = 0; i < 62; i++) begin
        if (i >= (1 << l)) begin
          gg[l+1][i] = gg[l][i] | (pp[l][i] & gg[l][i - (1 << l)]);
          pp[l+1][i] = pp[l][i] & pp[l][i - (1 << l)];
        end else begin
          gg[l+1][i] = gg[l][i];
          pp[l+1][i] = pp[l][i];
        end
      end
    end
    return (a[62] ^ b[62]) ^ gg[LV][61];
  endfunction

  // ---- state ----
  logic               prep_q, prep2_q;
  logic [6:0]         sq_stop_q;
  logic               is_d_q, is_sqrt_q, ill_q, spec_q, sgn_q;
  logic [2:0]         rm_q;
  logic [63:0]        spec_res_q;
  logic [4:0]         spec_flg_q;
  logic signed [12:0] exp_q;
  logic [4:0]         iters_left_q;

  // Carry-save partial remainder (63b covers both FDIV 60b and FSQRT 63b cleanly)
  logic [62:0]        ws_q, wc_q;
  // Divisor (FDIV: {5'd0, mb, 2'b00} -> 60b active) or prep_q=1 packed metadata
  logic [59:0]        dvs_q;
  // On-the-fly quotient/root pair:
  //   FDIV:  shifting Q, QM (56b active, LSBs grow at bottom)
  //   FSQRT: fixed-position Q_fix, QM_fix (bit 54 = 0.5, bit 55 = 1.0)
  logic [55:0]        q_q, qm_q;
  // FSQRT: one-hot LSB marker (starts at 1<<46 for j=4, shifts >>2 per step)
  logic [46:0]        sq_lsb_q;
  // Pre-decoded QDS divisor index for FDIV (mb[51:49])
  logic [2:0]         div_idx_q;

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
    /* verilator lint_off UNUSEDSIGNAL */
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
  logic [62:0]        acc_ws, acc_wc;
  logic [59:0]        acc_dvs;
  logic [55:0]        acc_qo, acc_qm;

  /* verilator lint_off LATCH */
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
    // Reuse registers during prep_q == 1 to avoid extra S0->S1 FFs
    acc_ws   = {5'd0, lza, ma_raw};
    acc_wc   = 63'd0;
    acc_dvs  = {8'd0, mb_raw};
    acc_qo   = {22'd0, ezb, eza, lzb, eb, ea};
    acc_qm   = 56'd0;
  end
  /* verilator lint_on LATCH */

  // ---- S1a prep-cycle (pure FF inputs): subnormal shift + ma<mb / s_top compare ----
  logic signed [12:0] s1a_exp;
  logic [4:0]         s1a_iters;
  logic [62:0]        s1a_ws, s1a_wc;
  logic [59:0]        s1a_dvs;
  logic [55:0]        s1a_qo, s1a_qm;
  logic [6:0]         s1a_stop;
  logic [2:0]         s1a_div_idx;
  logic               s1a_lt;

  /* verilator lint_off LATCH */
  always_comb begin
    logic [51:0] ma_raw_s1, mb_raw_s1;
    logic [5:0]  lza_s1, lzb_s1;
    logic        eza_s1, ezb_s1;
    logic signed [12:0] ea_s1, eb_s1;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [63:0] norm_a, norm_b;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [52:0] ma, mb;
    logic [54:0] rad;
    logic [11:0] rad_top;
    logic [6:0]  s_top;

    ma_raw_s1 = ws_q[51:0];
    lza_s1    = ws_q[57:52];
    mb_raw_s1 = dvs_q[51:0];
    ea_s1     = $signed(q_q[12:0]);
    eb_s1     = $signed(q_q[25:13]);
    lzb_s1    = q_q[31:26];
    eza_s1    = q_q[32];
    ezb_s1    = q_q[33];

    norm_a = {ma_raw_s1, 12'd0} << lza_s1;
    norm_b = {mb_raw_s1, 12'd0} << lzb_s1;
    ma     = eza_s1 ? norm_a[63:11] : {1'b1, ma_raw_s1};
    mb     = ezb_s1 ? norm_b[63:11] : {1'b1, mb_raw_s1};

    s1a_lt      = (ma < mb);
    s1a_div_idx = mb[51:49];
    s1a_wc      = 63'd0;
    s1a_stop    = 7'd32;

    if (is_sqrt_q) begin
      if (ea_s1[0]) begin
        rad     = {ma, 2'b00};
        s1a_exp = (ea_s1 - 13'sd1) >>> 1;
      end else begin
        rad     = {1'b0, ma, 1'b0};
        s1a_exp = ea_s1 >>> 1;
      end
      rad_top = rad[54:43];
      s_top   = 7'd32;
      for (int k = 32; k <= 63; k++) begin
        if (rad_top > 12'(k * k + k)) s_top = 7'(k + 1);
      end
      s1a_stop  = s_top;
      s1a_ws    = {8'd0, rad};
      s1a_dvs   = 60'd0;
      s1a_qo    = {s_top, 49'd0};
      s1a_qm    = {7'(s_top - 7'd1), 49'd0};
      s1a_iters = is_d_q ? 5'd24 : 5'd10;
    end else begin
      s1a_exp   = s1a_lt ? (ea_s1 - eb_s1 - 13'sd1) : (ea_s1 - eb_s1);
      s1a_ws    = s1a_lt ? {9'd0, ma, 1'b0} : {10'd0, ma};
      s1a_dvs   = {5'd0, mb, 2'b00};
      s1a_qo    = 56'd0;
      s1a_qm    = 56'd0;
      s1a_iters = is_d_q ? 5'd28 : 5'd13;
    end
  end
  /* verilator lint_on LATCH */

  // ---- S1b prep-cycle (pure FF inputs): FSQRT s_top^2 subtract & << 5 (FDIV passthrough) ----
  logic [62:0] s1b_ws;
  logic [46:0] s1b_sq_lsb;
  always_comb begin
    logic [13:0] s_sq;
    s_sq       = 14'(sq_stop_q) * 14'(sq_stop_q);
    s1b_ws     = is_sqrt_q ? ((ws_q - {6'd0, s_sq, 43'd0}) << 5) : ws_q;
    s1b_sq_lsb = 47'd1 << 46;
  end

  // ---- run-cycle: Carry-Save Radix-4 SRT (8b CPA -> QDS -> 5:1 mux (~X + hot-1 cin) -> 3:2 CSA -> OTF) ----
  logic [62:0] run_ws, run_wc;
  logic [55:0] run_qo, run_qm;
  logic [46:0] run_sq_lsb;

  always_comb begin
    logic [62:0]       ws_sh, wc_sh, add_v, d_ext;
    logic [7:0]        w_hat_u;
    logic signed [7:0] w_hat;
    logic [2:0]        idx;
    logic signed [2:0] q_dig;
    logic [62:0]       lsb_ext;
    logic [55:0]       lsb_56;
    logic              neg_sel;

    ws_sh   = ws_q << 2;
    wc_sh   = wc_q << 2;
    w_hat_u = ws_sh[57:50] + wc_sh[57:50];
    w_hat   = $signed(w_hat_u);

    idx   = is_sqrt_q ? (q_q[55] ? 3'd7 : q_q[53:51]) : div_idx_q;
    q_dig = srt4_qds(w_hat, idx);

    d_ext   = {3'd0, dvs_q};
    lsb_ext = {16'd0, sq_lsb_q};
    lsb_56  = {9'd0, sq_lsb_q};

    // Replace -X with ~X + hot-1 cin folded into wc_sh[0] (guaranteed 0 after << 2)!
    // ZERO carry-propagate negators inside the inner loop.
    neg_sel = (q_dig == 3'sd2) || (q_dig == 3'sd1);
    if (is_sqrt_q) begin
      unique case (q_dig)
        3'sd2:   add_v = ~({6'd0, q_q, 1'b0} | (lsb_ext << 2));
        3'sd1:   add_v = ~({7'd0, q_q} | lsb_ext);
        3'sd0:   add_v = 63'd0;
        -3'sd1:  add_v = ({7'd0, qm_q} | (lsb_ext << 2) | (lsb_ext << 1) | lsb_ext);
        default: add_v = ({6'd0, qm_q, 1'b0} | (lsb_ext << 3) | (lsb_ext << 2)); // -2
      endcase
    end else begin
      unique case (q_dig)
        3'sd2:   add_v = ~(d_ext << 1);
        3'sd1:   add_v = ~d_ext;
        3'sd0:   add_v = 63'd0;
        -3'sd1:  add_v = d_ext;
        default: add_v = (d_ext << 1); // -2
      endcase
    end

    // 3:2 Carry-Save Adder with hot-1 cin inserted at free bit 0 of run_wc
    run_ws = ws_sh ^ wc_sh ^ add_v;
    run_wc = (((ws_sh & wc_sh) | (ws_sh & add_v) | (wc_sh & add_v)) << 1) | {62'd0, neg_sel};

    // Pre-compute all 5 OTF next-(Q, QM) candidates IN PARALLEL with 8b CPA + QDS
    // so late QDS q_dig drives only a single final 5:1 mux into (q_q, qm_q).
    begin
      logic [55:0] q_p2, q_p1, q_0, q_m1, q_m2;
      logic [55:0] qm_p2, qm_p1, qm_0, qm_m1, qm_m2;
      if (is_sqrt_q) begin
        q_p2  = q_q  | (lsb_56 << 2);
        qm_p2 = q_q  | (lsb_56 << 1);
        q_p1  = q_q  | (lsb_56 << 1);
        qm_p1 = q_q;
        q_0   = q_q;
        qm_0  = qm_q | (lsb_56 << 2) | (lsb_56 << 1);
        q_m1  = qm_q | (lsb_56 << 2) | (lsb_56 << 1);
        qm_m1 = qm_q | (lsb_56 << 2);
        q_m2  = qm_q | (lsb_56 << 2);
        qm_m2 = qm_q | (lsb_56 << 1);
      end else begin
        q_p2  = {q_q[53:0],  2'b10}; qm_p2 = {q_q[53:0],  2'b01};
        q_p1  = {q_q[53:0],  2'b01}; qm_p1 = {q_q[53:0],  2'b00};
        q_0   = {q_q[53:0],  2'b00}; qm_0  = {qm_q[53:0], 2'b11};
        q_m1  = {qm_q[53:0], 2'b11}; qm_m1 = {qm_q[53:0], 2'b10};
        q_m2  = {qm_q[53:0], 2'b10}; qm_m2 = {qm_q[53:0], 2'b01};
      end
      unique case (q_dig)
        3'sd2:   begin run_qo = q_p2; run_qm = qm_p2; end
        3'sd1:   begin run_qo = q_p1; run_qm = qm_p1; end
        3'sd0:   begin run_qo = q_0;  run_qm = qm_0;  end
        -3'sd1:  begin run_qo = q_m1; run_qm = qm_m1; end
        default: begin run_qo = q_m2; run_qm = qm_m2; end
      endcase
      run_sq_lsb = is_sqrt_q ? (sq_lsb_q >> 2) : sq_lsb_q;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      prep_q       <= 1'b0;
      prep2_q      <= 1'b0;
      sq_stop_q    <= 7'd0;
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
      ws_q         <= 63'd0;
      wc_q         <= 63'd0;
      dvs_q        <= 60'd0;
      q_q          <= 56'd0;
      qm_q         <= 56'd0;
      sq_lsb_q     <= 47'd0;
      div_idx_q    <= 3'd0;
    end else if (accept) begin
      prep_q       <= acc_prep;
      prep2_q      <= 1'b0;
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
      ws_q         <= acc_ws;
      wc_q         <= acc_wc;
      dvs_q        <= acc_dvs;
      q_q          <= acc_qo;
      qm_q         <= acc_qm;
    end else if (run && !spec_q && !ill_q && prep_q) begin
      prep_q       <= 1'b0;
      prep2_q      <= 1'b1;
      sq_stop_q    <= s1a_stop;
      exp_q        <= s1a_exp;
      iters_left_q <= s1a_iters;
      ws_q         <= s1a_ws;
      wc_q         <= s1a_wc;
      dvs_q        <= s1a_dvs;
      q_q          <= s1a_qo;
      qm_q         <= s1a_qm;
      div_idx_q    <= s1a_div_idx;
    end else if (run && !spec_q && !ill_q && prep2_q) begin
      prep2_q      <= 1'b0;
      ws_q         <= s1b_ws;
      sq_lsb_q     <= s1b_sq_lsb;
    end else if (run && !spec_q && !ill_q && (iters_left_q != 5'd0)) begin
      iters_left_q <= iters_left_q - 5'd1;
      ws_q         <= run_ws;
      wc_q         <= run_wc;
      q_q          <= run_qo;
      qm_q         <= run_qm;
      sq_lsb_q     <= run_sq_lsb;
    end
  end

  // ---- result resolution (parallel CS zero-det + precomputed sig+1 + thermometer subnorm) & IEEE rounding ----
  /* verilator lint_off LATCH */
  always_comb begin
    logic [62:0] corr, cs_s, cs_c;
    logic        w_neg, rem_nz_pos, rem_nz_neg, rem_nz;
    /* verilator lint_off UNUSEDSIGNAL */
    logic [55:0] q_fin;
    logic [54:0] sig55;   // [54]=1 (implicit), [53:2]=52b mant, [1]=g, [0]=s
    /* verilator lint_on UNUSEDSIGNAL */

    result  = 64'd0;
    fflags  = 5'd0;
    illegal = ill_q;

    // 1) Sign of (ws_q + wc_q) via 63b Kogge-Stone carry tree (bit 62 only)
    w_neg = ks_sign63(ws_q, wc_q);
    q_fin = w_neg ? qm_q : q_q;

    // 2) Parallel 3:2 CSA + 2-gate carry-save zero detector for BOTH (ws+wc == 0) and (ws+wc+corr == 0)
    //    Identity: (X + Y) mod 2^63 == 0  iff  (X ^ Y) == {(X[61:0] | Y[61:0]), 1'b0}
    if (is_sqrt_q) begin
      // For exact square when w_final < 0: w_final + (2*QM_fix + lsb_final) == 0
      //   D (j=27): last lsb was 1<<0  -> corr = (qm_q << 1) | 1
      //   S (j=13): last lsb was 1<<28 -> corr = (qm_q << 1) | (1<<28)
      corr = is_d_q ? ({6'd0, qm_q, 1'b0} | 63'd1) : ({6'd0, qm_q, 1'b0} | (63'd1 << 28));
    end else begin
      corr = {3'd0, dvs_q};
    end
    cs_s       = ws_q ^ wc_q ^ corr;
    cs_c       = ((ws_q & wc_q) | (ws_q & corr) | (wc_q & corr)) << 1;
    rem_nz_pos = |((ws_q ^ wc_q) ^ {ws_q[61:0] | wc_q[61:0], 1'b0});
    rem_nz_neg = |((cs_s ^ cs_c) ^ {cs_s[61:0] | cs_c[61:0], 1'b0});
    rem_nz     = w_neg ? rem_nz_neg : rem_nz_pos;

    if (is_sqrt_q) begin
      // Q_fix[54]=1, [53:2]=52b mant, [1]=g
      sig55 = {q_fin[54:1], rem_nz};
    end else if (is_d_q) begin
      // FDIV.D (28 iters): q_fin[54]=1, [53:2]=52b mant, [1]=g, [0]=s0
      sig55 = {q_fin[54:1], q_fin[0] | rem_nz};
    end else begin
      // FDIV.S (13 iters): q_fin[24]=1, [23:1]=23b mant, [0]=g, rem_nz=s
      sig55 = {q_fin[24:1], 29'd0, q_fin[0], rem_nz};
    end

    if (ill_q) begin
      result = 64'd0;
      fflags = 5'd0;
    end else if (spec_q) begin
      result = spec_res_q;
      fflags = spec_flg_q;
    end else if (is_d_q) begin
      logic signed [12:0] e_biased, e_biased_p1;
      e_biased    = exp_q + 13'sd1023;
      e_biased_p1 = exp_q + 13'sd1024;
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [52:0] q_p1, qm_p1, mant_p1, mant_inc;
        logic signed [12:0] e_out;
        // Precompute mantissa + 1 from pure FFs in parallel with w_neg / rem_nz / rinc
        q_p1     = {1'b0, q_q[53:2]}  + 53'd1;
        qm_p1    = {1'b0, qm_q[53:2]} + 53'd1;
        mant_p1  = w_neg ? qm_p1 : q_p1;
        g        = sig55[1];
        s        = sig55[0];
        rinc     = fp_round_inc(rm_q, sgn_q, sig55[2], g, s);
        mant_inc = rinc ? mant_p1 : {1'b0, sig55[53:2]};
        e_out    = mant_inc[52] ? e_biased_p1 : e_biased;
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
        /* verilator lint_off UNUSEDSIGNAL */
        logic [54:0] sh_pos, sh_neg, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost_pos, lost_neg, lost, g, s, rinc, tiny_after;
        logic [51:0] mant_base;
        logic [52:0] sh_pos_p1, sh_neg_p1, mant_p1, mant_inc;
        // Fold rsh = 1 - (exp_q + 1023) = -1022 - exp_q >= 1 (pure FF); bit 0 always shifts into lost!
        rsh = 13'(-13'sd1022 - exp_q);
        for (int b = 0; b < 55; b++) smask[b] = (rsh[5:0] > 6'(b));
        sh_pos    = {q_q[54:1],  1'b0} >> rsh[5:0];
        sh_neg    = {qm_q[54:1], 1'b0} >> rsh[5:0];
        sh_pos_p1 = {1'b0, sh_pos[53:2]} + 53'd1;
        sh_neg_p1 = {1'b0, sh_neg[53:2]} + 53'd1;
        lost_pos  = |({q_q[54:1],  1'b0} & smask);
        lost_neg  = |({qm_q[54:1], 1'b0} & smask);
        if (rsh >= 13'd55) begin
          shifted   = 55'd0;
          g         = 1'b0;
          s         = 1'b1;
          mant_base = 52'd0;
          mant_p1   = 53'd1;
        end else begin
          shifted   = w_neg ? sh_neg : sh_pos;
          lost      = (w_neg ? lost_neg : lost_pos) | sig55[0];
          g         = shifted[1];
          s         = shifted[0] | lost;
          mant_base = shifted[53:2];
          mant_p1   = w_neg ? sh_neg_p1 : sh_pos_p1;
        end
        rinc       = fp_round_inc(rm_q, sgn_q, shifted[2], g, s);
        mant_inc   = rinc ? mant_p1 : {1'b0, mant_base};
        tiny_after = !((e_biased == 13'sd0) && (&sig55[53:2]) &&
                       fp_round_inc(rm_q, sgn_q, sig55[2], sig55[1], sig55[0]));
        fflags[FLG_NX] = g | s;
        fflags[FLG_UF] = (g | s) && tiny_after;
        result         = {sgn_q, 10'd0, mant_inc[52], mant_inc[51:0]};
      end
    end else begin
      logic signed [12:0] e_biased, e_biased_p1;
      logic [24:0]        s_hi_pos, s_hi_neg;
      /* verilator lint_off UNUSEDSIGNAL */
      logic [25:0]        sig26;
      /* verilator lint_on UNUSEDSIGNAL */
      e_biased    = exp_q + 13'sd127;
      e_biased_p1 = exp_q + 13'sd128;
      s_hi_pos    = is_sqrt_q ? q_q[54:30]  : q_q[24:0];
      s_hi_neg    = is_sqrt_q ? qm_q[54:30] : qm_q[24:0];
      sig26       = {w_neg ? s_hi_neg : s_hi_pos, is_sqrt_q ? (q_fin[29] | rem_nz) : rem_nz};
      if (e_biased >= 13'sd1) begin
        logic        g, s, rinc;
        logic [23:0] q_p1, qm_p1, mant_p1, mant_inc;
        logic signed [12:0] e_out;
        q_p1     = {1'b0, s_hi_pos[23:1]} + 24'd1;
        qm_p1    = {1'b0, s_hi_neg[23:1]} + 24'd1;
        mant_p1  = w_neg ? qm_p1 : q_p1;
        g        = sig26[1];
        s        = sig26[0];
        rinc     = fp_round_inc(rm_q, sgn_q, sig26[2], g, s);
        mant_inc = rinc ? mant_p1 : {1'b0, sig26[24:2]};
        e_out    = mant_inc[23] ? e_biased_p1 : e_biased;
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
        /* verilator lint_off UNUSEDSIGNAL */
        logic [25:0] sh_pos, sh_neg, shifted, smask;
        /* verilator lint_on UNUSEDSIGNAL */
        logic        lost_pos, lost_neg, lost, g, s, rinc, tiny_after;
        logic [22:0] mant_base;
        logic [23:0] sh_pos_p1, sh_neg_p1, mant_p1, mant_inc;
        // Fold rsh = 1 - (exp_q + 127) = -126 - exp_q >= 1 (pure FF); bit 0 always shifts into lost!
        rsh = 13'(-13'sd126 - exp_q);
        for (int b = 0; b < 26; b++) smask[b] = (rsh[4:0] > 5'(b));
        sh_pos    = {s_hi_pos, 1'b0} >> rsh[4:0];
        sh_neg    = {s_hi_neg, 1'b0} >> rsh[4:0];
        sh_pos_p1 = {1'b0, sh_pos[24:2]} + 24'd1;
        sh_neg_p1 = {1'b0, sh_neg[24:2]} + 24'd1;
        lost_pos  = |({s_hi_pos, 1'b0} & smask);
        lost_neg  = |({s_hi_neg, 1'b0} & smask);
        if (rsh >= 13'd26) begin
          shifted   = 26'd0;
          g         = 1'b0;
          s         = 1'b1;
          mant_base = 23'd0;
          mant_p1   = 24'd1;
        end else begin
          shifted   = w_neg ? sh_neg : sh_pos;
          lost      = (w_neg ? lost_neg : lost_pos) | sig26[0];
          g         = shifted[1];
          s         = shifted[0] | lost;
          mant_base = shifted[24:2];
          mant_p1   = w_neg ? sh_neg_p1 : sh_pos_p1;
        end
        rinc       = fp_round_inc(rm_q, sgn_q, shifted[2], g, s);
        mant_inc   = rinc ? mant_p1 : {1'b0, mant_base};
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
