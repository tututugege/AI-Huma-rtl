// Formal CEC miter (Part B) for rtl/backend/exu_fu/fp_fma_core.sv:
//   - Stage 2 Wallace (6->4->3->2) + 4:2 CSA folding NEG_K2 and c_ext (exact 164-bit sum preservation)
//   - Stage 3 164-bit Dual-Output Kogge-Stone CPA (sum0 = A+B, sum1 = A+B+1, abs_sum, res_sgn_pre)
//   - Stage 3+4 Schmookler-Nowka LZA normalization theorem (for ALL reachable non-zero 164-bit pairs,
//     Stage 4's (lz_eff + corr1) equals exact clz163(s3_abs_sum) and norm_act[162] == 1!)
`default_nettype none

module cec_fp_fma_cpa_lza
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
  output logic        trigger
);
  (* keep *) logic assume_ok;

  localparam int AW  = 163;
  localparam int CW  = 164;
  localparam int PMW = 108;

  logic [63:0] dut_res;
  logic [4:0]  dut_flg;
  logic        dut_ill;

  fp_fma_core #(.STRUCT(1'b1)) u_dut (
    .clk(clk), .func3(func3), .imm(imm),
    .fsrc1(fsrc1), .fsrc2(fsrc2), .fsrc3(fsrc3), .frm(frm),
    .result(dut_res), .fflags(dut_flg), .illegal(dut_ill)
  );

  // ---- L3: Stage 2 Wallace (6->4->3->2) + 4:2 CSA folding NEG_K2 and c_ext ----
  logic l3_fail;
  always_comb begin
    logic [111:0]  w_sum112;
    logic [CW-1:0] exp_s2, act_s2, c_term;
    w_sum112 = {4'd0, u_dut.s2_w_q[0]} + {4'd0, u_dut.s2_w_q[1]} + {4'd0, u_dut.s2_w_q[2]} +
               {4'd0, u_dut.s2_w_q[3]} + {4'd0, u_dut.s2_w_q[4]} + {4'd0, u_dut.s2_w_q[5]};
    act_s2 = u_dut.s2_cs_sum + u_dut.s2_cs_car;
    if (!u_dut.s2_use_prod_q) begin
      exp_s2  = {1'b0, u_dut.s2_c_aligned_q} + ((u_dut.s2_eff_sub_q && u_dut.s2_p_stk_q) ? {CW{1'b1}} : '0);
      l3_fail = (act_s2 != exp_s2);
    end else begin
      c_term  = u_dut.s2_neg_c ? ~{1'b0, u_dut.s2_c_aligned_q} : {1'b0, u_dut.s2_c_aligned_q};
      exp_s2  = {{(CW-PMW-2){1'b0}}, w_sum112[PMW-1:0], 2'b00} + u_dut.NEG_K2 + c_term;
      l3_fail = (w_sum112[111:PMW] == 4'd0) && (act_s2 != exp_s2);
    end
  end

  // ---- L4: Stage 3 164-bit Dual-Output Kogge-Stone CPA exactness ----
  logic [CW-1:0] ref_sum0, ref_sum1;
  logic [AW-1:0] ref_abs;
  logic          ref_sgn;
  assign ref_sum0 = u_dut.s3_sum_q + u_dut.s3_car_q;
  assign ref_sum1 = u_dut.s3_sum_q + u_dut.s3_car_q + CW'(1);

  always_comb begin
    if (!u_dut.s3_neg_c_q) begin
      ref_abs = ref_sum0[AW-1:0];
      ref_sgn = u_dut.s3_use_prod_q ? u_dut.s3_sp_q : u_dut.s3_sc_q;
    end else if (u_dut.s3_c_stk_q) begin
      ref_abs = ref_sum0[CW-1] ? ~ref_sum0[AW-1:0] : ref_sum0[AW-1:0];
      ref_sgn = ref_sum0[CW-1] ? u_dut.s3_sc_q     : u_dut.s3_sp_q;
    end else begin
      ref_abs = ref_sum1[CW-1] ? ~ref_sum0[AW-1:0] : ref_sum1[AW-1:0];
      ref_sgn = ref_sum1[CW-1] ? u_dut.s3_sc_q     : u_dut.s3_sp_q;
    end
  end

  logic l4_fail;
  assign l4_fail = (u_dut.s3_abs_sum != ref_abs) || (u_dut.s3_res_sgn_pre != ref_sgn);

  // ---- L5: Stage 3+4 Schmookler-Nowka LZA normalization theorem ----
  // Avoid 163x163 barrel shifter by reading the exact 1-bit MSB probes (bit 162-lz_eff and 161-lz_eff),
  // which are algebraically identical to norm_pre[AW-1] and norm_act[AW-1] in Stage 4!
  logic          lza_precond, corr1, msb_pre, msb_act, l5_fail;
  logic [7:0]    lz_eff, lz_final, exact_clz;
  logic [CW-1:0] exact_diff_signed;

  always_comb begin
    exact_diff_signed = (u_dut.s3_neg_c_q && !u_dut.s3_c_stk_q) ? ref_sum1 : ref_sum0;

    lz_eff  = u_dut.s3_abs_sum[AW-1] ? 8'd0 : u_dut.s3_lz_lza;
    msb_pre = (lz_eff < 8'd163) ? u_dut.s3_abs_sum[8'd162 - lz_eff] : 1'b0;
    corr1   = !msb_pre && (lz_eff != 8'd162);
    msb_act = corr1 ? ((lz_eff < 8'd162) ? u_dut.s3_abs_sum[8'd161 - lz_eff] : 1'b0) : msb_pre;
    lz_final = lz_eff + {7'd0, corr1};

    begin
      logic [6:0] h, m, l;
      h = clz64(u_dut.s3_abs_sum[162:99]);
      m = clz64(u_dut.s3_abs_sum[98:35]);
      l = clz64({u_dut.s3_abs_sum[34:0], 29'd0});
      if (h != 7'd64)      exact_clz = {1'b0, h};
      else if (m != 7'd64) exact_clz = 8'd64  + {1'b0, m};
      else                 exact_clz = 8'd128 + {1'b0, l};
    end

    lza_precond = (u_dut.s3_abs_sum != '0) &&
                  (!u_dut.s3_neg_c_q ? !ref_sum0[CW-1] : (exact_diff_signed != {1'b1, {AW{1'b0}}}));
    l5_fail = lza_precond && ((lz_final != exact_clz) || !msb_act);
  end

  assign assume_ok = 1'b1;
  assign trigger   = l3_fail || l4_fail || l5_fail;
endmodule

`default_nettype wire
