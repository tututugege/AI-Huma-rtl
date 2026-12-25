// Formal CEC miter (Part A) for `ifdef SYNTHESIS dual-path rtl/backend/exu_fu/fp_fma_core.sv (STRUCT=1 vs STRUCT=0)
// Proves Stage 1 Radix-4 Booth 27-group + +K telescoping + exact < 2^108 non-overflow + Stage 1 Wallace 28->6
// directly on REAL u_dut.s1_w_out!
// Combined with cec_fp_fma_cpa_lza (Stage 2 CSA + Stage 3 KS-164 CPA + LZA), mathematically closes STRUCT=1 == STRUCT=0!
`default_nettype none

module cec_fp_fma_core_struct
  import ttg_cfg_pkg::*;
  import fp_arith_pkg::*;
(
  input  logic        clk,
  input  logic [2:0]  func3,
  input  logic [31:0] imm,
  input  logic [63:0] fsrc1,
  input  logic [63:0] fsrc2,
  input  logic [63:0] fsrc3,
  input  logic [2:0]  frm,
  input  logic [107:0] fa_a,
  input  logic [107:0] fa_b,
  input  logic [107:0] fa_c,
  output logic        trigger
);
  (* keep *) logic assume_ok;

  localparam int PMW = 108;
  localparam int NB  = 27;
  localparam int NC  = 28;
  localparam logic [PMW-1:0] K_CONST = 108'haaaaaaaaaaaaa80000000000000;

  logic [63:0] dut_res;
  logic [4:0]  dut_flg;
  logic        dut_ill;

  fp_fma_core #(.STRUCT(1'b1)) u_dut (
    .clk(clk), .func3(func3), .imm(imm),
    .fsrc1(fsrc1), .fsrc2(fsrc2), .fsrc3(fsrc3), .frm(frm),
    .result(dut_res), .fflags(dut_flg), .illegal(dut_ill)
  );

  // ---- L0: Universal 108-bit 3:2 CSA sum-preservation identity on unconstrained (fa_a, fa_b, fa_c) ----
  // Together with cout_107==0 at every triplet in L2, guarantees exact integer (non-wrapping) sum preservation!
  logic l0_fail;
  assign l0_fail = (({4'd0, fa_a} + {4'd0, fa_b} + {4'd0, fa_c}) !=
                    ({4'd0, (fa_a ^ fa_b ^ fa_c)} +
                     ({3'd0, ((fa_a & fa_b) | (fa_a & fa_c) | (fa_b & fa_c)), 1'b0})));

  // ---- L1: Radix-4 Booth 27-group EXACT signed 112-bit telescoping identity + < 2^108 non-overflow ----
  // ---- L2: Stage 1 Wallace 28->6 exact 3:2 CSA structure + zero bit-107 carry-out on REAL u_dut.s1_w_out ----
  logic           l1_fail, l2_fail;
  logic [PMW-1:0] b_rows [NC];

  always_comb begin
    logic [55:0]         a1, a2, b_pad;
    logic signed [111:0] a_ext112;
    logic [111:0]        k_acc112;
    logic [PMW-1:0]      s_vec_ref;
    logic signed [55:0]  b_recon;
    logic [111:0]        max_sum112;

    l1_fail   = 1'b0;
    a1        = {3'd0, u_dut.s1_ma_q};
    a2        = {2'd0, u_dut.s1_ma_q, 1'b0};
    b_pad     = {2'b00, u_dut.s1_mb_q, 1'b0};
    a_ext112  = {59'd0, u_dut.s1_ma_q};
    b_recon   = '0;
    k_acc112  = '0;
    s_vec_ref = '0;

    for (int j = 0; j < NB; j++) begin
      logic [2:0]          win;
      logic [55:0]         mag, pp;
      logic signed [111:0] term_exp112, term_act112;
      logic [111:0]        kj112;
      logic                neg_j;
      win = b_pad[2*j +: 3];
      case (win)
        3'b000, 3'b111: begin neg_j = 1'b0; mag = '0; term_exp112 = '0;                        end
        3'b001, 3'b010: begin neg_j = 1'b0; mag = a1; term_exp112 =  (a_ext112 << (2 * j));    b_recon = b_recon + (56'sd1 << (2 * j)); end
        3'b011:         begin neg_j = 1'b0; mag = a2; term_exp112 =  (a_ext112 << (2 * j + 1));b_recon = b_recon + (56'sd2 << (2 * j)); end
        3'b100:         begin neg_j = 1'b1; mag = a2; term_exp112 = -(a_ext112 << (2 * j + 1));b_recon = b_recon - (56'sd2 << (2 * j)); end
        default:        begin neg_j = 1'b1; mag = a1; term_exp112 = -(a_ext112 << (2 * j));    b_recon = b_recon - (56'sd1 << (2 * j)); end
      endcase
      pp               = neg_j ? ~mag : mag;
      b_rows[j]        = PMW'({~pp[55], pp[54:0]}) << (2 * j);
      s_vec_ref[2 * j] = neg_j;

      // Exact signed 112-bit identity (NO mod 2^108 wraparound!):
      //   b_rows[j] + (neg_j << 2j) - 2^(55+2j) == d_j * ma * 2^(2j) in Z
      kj112       = (112'd1 << (55 + 2 * j));
      k_acc112    = k_acc112 + kj112;
      term_act112 = $signed({4'd0, b_rows[j]}) + $signed(112'(neg_j) << (2 * j)) - $signed(kj112);
      if (term_act112 != term_exp112) l1_fail = 1'b1;
    end
    b_rows[NB] = s_vec_ref;
    if (b_recon != $signed({3'b000, u_dut.s1_mb_q})) l1_fail = 1'b1;
    if (k_acc112 != {4'd0, K_CONST}) l1_fail = 1'b1;
    // Since ma, mb <= 2^53 - 1 and sum(b_rows[0..27]) == ma*mb + K in Z, prove (2^53-1)^2 + K < 2^108!
    max_sum112 = (112'h0000_0000_0000_001f_ffff_ffff_ffff * 112'h0000_0000_0000_001f_ffff_ffff_ffff) + {4'd0, K_CONST};
    if (max_sum112[111:PMW] != 4'd0) l1_fail = 1'b1;

    // Reference 28->6 Wallace compression step-by-step check against REAL u_dut.s1_w_out:
    // By L0 + cout_107==0 at every triplet, every 3:2 CSA preserves the exact integer sum < 2^108!
    begin
      logic [PMW-1:0] w [5][NC];
      int n;
      for (int i = 0; i < NC; i++) w[0][i] = b_rows[i];
      n = NC;
      l2_fail = 1'b0;
      for (int l = 0; l < 4; l++) begin
        for (int g = 0; g < n / 3; g++) begin
          logic [PMW-1:0] x0, x1, x2, s_g, maj_g, c_g;
          x0    = w[l][3*g];
          x1    = w[l][3*g + 1];
          x2    = w[l][3*g + 2];
          s_g   = x0 ^ x1 ^ x2;
          maj_g = (x0 & x1) | (x0 & x2) | (x1 & x2);
          c_g   = maj_g << 1;
          w[l+1][2*g]     = s_g;
          w[l+1][2*g + 1] = c_g;
          // Prove ZERO bit-107 carry-out loss at every single Wallace compressor!
          if (maj_g[PMW-1]) l2_fail = 1'b1;
        end
        for (int k = 0; k < n % 3; k++) w[l+1][2*(n/3) + k] = w[l][3*(n/3) + k];
        n = 2 * (n / 3) + (n % 3);
      end
      // Prove REAL u_dut.s1_w_out[0..5] matches the proved-exact 4-level compressed rows!
      for (int r = 0; r < 6; r++) begin
        if (u_dut.s1_w_out[r] != w[4][r]) l2_fail = 1'b1;
      end
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = l0_fail || l1_fail || l2_fail;
endmodule

`default_nettype wire
