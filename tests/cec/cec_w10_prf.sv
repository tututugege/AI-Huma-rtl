// Formal Bitwuzla CEC miter for Wave 10 Track 3 (W10-T3) strictly 0-cycle PRF combinational cuts:
//   1. prf.sv:620 (#21): direct 1-bit ld_box_w_d = is_w | is_h, ld_box_h_d = is_h vs legacy 32b/16b compare
//   2. prf_bypass.sv (production module): parallel byp_data/any_byp + root 2:1 mux vs golden fu > lsu > wb > rf
//   3. prf_regfile.sv: balanced 2-level AOI22/OAI22 -> NOR2 -> NAND2 8:1->8:1 Lo & 4:1->8:1 Hi + sext_one_n fusion
`default_nettype none

module cec_w10_prf
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
(
  // ---- 1. prf.sv:620 NaN-box equivalence inputs ----
  input  logic [XLEN_BITS-1:0]     ld_res,
  input  logic                     ld_is_w,
  input  logic                     ld_is_h,

  // ---- 2. prf_bypass production module inputs (W=8 bit-slice: all 64 bits are structurally identical) ----
  input  logic                     bp_src_en,
  input  logic [PRF_IDX_WIDTH-1:0] bp_src_preg,
  input  logic [15:0]              bp_rf_sel,
  input  logic [16*8-1:0]          bp_rf_bank_flat,
  input  logic [10:0]              bp_wb_hits,
  input  logic [11*8-1:0]          bp_wb_res_flat,
  input  logic [5:0]               bp_fu_sel,
  input  logic [6*8-1:0]           bp_fu_res_flat,
  input  logic [3:0]               bp_lsu_valid,
  input  logic [4*9-1:0]           bp_lsu_preg_flat,
  input  logic [4*8-1:0]           bp_lsu_res_flat,

  // ---- 3. prf_regfile balanced 8:1->8:1 Lo & 4:1->8:1 Hi + sext_one_n readout (1-bit slice + sign bit) ----
  input  logic [63:0]              rf_lo_bits,
  input  logic [63:0]              rf_sign_bits,
  input  logic [7:0]               rf_lo_sel,
  input  logic [7:0]               rf_hi_sel,
  input  logic [31:0]              rf_hi_bits,
  input  logic [3:0]               rf_h0_oh,
  input  logic [7:0]               rf_h1_oh8,
  input  logic                     rf_rd_hi_valid,

  output logic                     trigger
);
  (* keep *) logic assume_ok;

  // =========================================================================
  // Proof 1: prf.sv:620 ld_box_w_d / ld_box_h_d exact equivalence
  // =========================================================================
  logic [FW-1:0] ld_fres;
  logic          old_box_w, old_box_h, new_box_w, new_box_h;
  logic [FW-1:0] old_fw_fres, new_fw_fres;

  assign ld_fres   = fp_load_data(ld_res, ld_is_w, ld_is_h);
  assign old_box_w = (ld_fres[FW-1:32] != ld_res[XLEN_BITS-1:32]);
  assign old_box_h = (ld_fres[31:16]   != ld_res[31:16]);
  assign new_box_w = ld_is_w | ld_is_h;
  assign new_box_h = ld_is_h;

  assign old_fw_fres = {old_box_w ? 32'hFFFF_FFFF : ld_res[XLEN_BITS-1:32],
                        old_box_h ? 16'hFFFF      : ld_res[31:16],
                        ld_res[15:0]};
  assign new_fw_fres = {new_box_w ? 32'hFFFF_FFFF : ld_res[XLEN_BITS-1:32],
                        new_box_h ? 16'hFFFF      : ld_res[31:16],
                        ld_res[15:0]};

  logic err_ld_box;
  assign err_ld_box = (old_fw_fres != new_fw_fres) || (new_fw_fres != ld_fres);

  // =========================================================================
  // Proof 2: production prf_bypass vs golden priority (fu > lsu > wb > rf)
  // =========================================================================
  localparam int W = 8;
  logic [W-1:0]             bp_rf_bank [16];
  logic [W-1:0]             bp_wb_res  [11];
  logic [W-1:0]             bp_fu_res  [6];
  logic [PRF_IDX_WIDTH-1:0] bp_lsu_preg [4];
  logic [W-1:0]             bp_lsu_res  [4];
  logic [W-1:0]             dut_rdata, ref_rdata;

  for (genvar i = 0; i < 16; i++) begin : g_ub
    assign bp_rf_bank[i] = bp_rf_bank_flat[i*W +: W];
  end
  for (genvar i = 0; i < 11; i++) begin : g_uw
    assign bp_wb_res[i] = bp_wb_res_flat[i*W +: W];
  end
  for (genvar i = 0; i < 6; i++) begin : g_uf
    assign bp_fu_res[i] = bp_fu_res_flat[i*W +: W];
  end
  for (genvar i = 0; i < 4; i++) begin : g_ul
    assign bp_lsu_preg[i] = bp_lsu_preg_flat[i*PRF_IDX_WIDTH +: PRF_IDX_WIDTH];
    assign bp_lsu_res[i]  = bp_lsu_res_flat[i*W +: W];
  end

  prf_bypass #(
    .WBL(11), .EXU_N(6), .LSUB_N(4), .NBANK(4), .K(4), .RF_N(16), .W(W)
  ) u_dut_byp (
    .src_en         (bp_src_en),
    .src_preg       (bp_src_preg),
    .rf_sel         (bp_rf_sel),
    .rf_bank_data   (bp_rf_bank),
    .wb_hits        (bp_wb_hits),
    .wb_result      (bp_wb_res),
    .fu_sel         (bp_fu_sel),
    .fu_result      (bp_fu_res),
    .lsu_byp_valid  (bp_lsu_valid),
    .lsu_byp_preg   (bp_lsu_preg),
    .lsu_byp_result (bp_lsu_res),
    .rdata          (dut_rdata)
  );

  // Structural precondition on rf_sel: bank bits match src_preg[1:0] (bank_arb invariant, SVA-checked)
  logic rf_sel_bank_ok;
  always_comb begin
    rf_sel_bank_ok = 1'b1;
    for (int b = 0; b < 4; b++) begin
      if (2'(b) != bp_src_preg[1:0]) begin
        if (|bp_rf_sel[b*4 +: 4]) rf_sel_bank_ok = 1'b0;
      end
    end
  end

  // Golden behavioral bypass reference (exact pre-W10 semantics)
  always_comb begin
    logic [W-1:0] rf_d, wb_d, fu_d, lsu_d;
    logic [3:0]   lhits;
    rf_d  = '0;
    wb_d  = '0;
    fu_d  = '0;
    lsu_d = '0;
    for (int i = 0; i < 16; i++) if (bp_rf_sel[i])  rf_d |= bp_rf_bank[i];
    for (int i = 0; i < 11; i++) if (bp_wb_hits[i]) wb_d |= bp_wb_res[i];
    for (int i = 0; i < 6;  i++) if (bp_fu_sel[i])  fu_d |= bp_fu_res[i];
    for (int i = 0; i < 4;  i++) begin
      lhits[i] = bp_lsu_valid[i] && (bp_src_preg < PRF_IDX_WIDTH'(PRF_NUM)) && (bp_lsu_preg[i] == bp_src_preg);
      if (lhits[i]) lsu_d |= bp_lsu_res[i];
    end
    if (!bp_src_en || (bp_src_preg == '0)) ref_rdata = '0;
    else if (|bp_fu_sel)                   ref_rdata = fu_d;
    else if (|lhits)                       ref_rdata = lsu_d;
    else if (|bp_wb_hits)                  ref_rdata = wb_d;
    else                                   ref_rdata = rf_d;
  end

  logic err_bypass;
  assign err_bypass = (dut_rdata != ref_rdata);

  // =========================================================================
  // Proof 3: prf_regfile balanced 2-level inverting Lo/Hi readout + sext_one_n
  // =========================================================================
  // Reference: flat ttg_onehot_mux 8:1->8:1 Lo + sign + 4:1->8:1 Hi + OR2 sext
  logic [1:0] ref_lo_grp [8];
  logic [1:0] ref_lo_out;
  for (genvar hi = 0; hi < 8; hi++) begin : g_ref_lo_hi
    logic [1:0] gin [8];
    for (genvar lo = 0; lo < 8; lo++) begin : g_ref_lo_lo
      assign gin[lo] = {rf_sign_bits[hi*8 + lo], rf_lo_bits[hi*8 + lo]};
    end
    ttg_onehot_mux #(.N(8), .W(2)) u_rlo (.sel(rf_lo_sel), .data(gin), .out(ref_lo_grp[hi]));
  end
  ttg_onehot_mux #(.N(8), .W(2)) u_rhi (.sel(rf_hi_sel), .data(ref_lo_grp), .out(ref_lo_out));

  logic [0:0] ref_hgrp [8];
  logic [0:0] ref_hi_pool;
  for (genvar q = 0; q < 8; q++) begin : g_ref_hq
    logic [0:0] hin [4];
    for (genvar i = 0; i < 4; i++) begin : g_in
      assign hin[i] = rf_hi_bits[q*4 + i];
    end
    ttg_onehot_mux #(.N(4), .W(1)) u_rh0 (.sel(rf_h0_oh), .data(hin), .out(ref_hgrp[q]));
  end
  ttg_onehot_mux #(.N(8), .W(1)) u_rh1 (.sel(rf_h1_oh8), .data(ref_hgrp), .out(ref_hi_pool));
  logic ref_hi_final;
  assign ref_hi_final = ref_hi_pool[0] | (!rf_rd_hi_valid && ref_lo_out[1]);

  // DUT balanced 2-level inverting tree (exact match to prf_regfile.sv g_lo_bal8 + g_hi_bal8)
  logic [7:0] hi_sel_n;
  logic [1:0] grp_lo_n [8];
  logic [1:0] hp0, hp1, hp2, hp3, lo_half0_n, lo_half1_n, dut_lo_out;
  assign hi_sel_n = ~rf_hi_sel;
  for (genvar hi = 0; hi < 8; hi++) begin : g_dut_hi
    logic [1:0] grp_in [8];
    logic [1:0] lp0_n, lp1_n, lp2_n, lp3_n, lq0, lq1;
    for (genvar lo = 0; lo < 8; lo++) begin : g_dut_lo
      assign grp_in[lo] = {rf_sign_bits[hi*8 + lo], rf_lo_bits[hi*8 + lo]};
    end
    assign lp0_n = ~((grp_in[0] & {2{rf_lo_sel[0]}}) | (grp_in[1] & {2{rf_lo_sel[1]}}));
    assign lp1_n = ~((grp_in[2] & {2{rf_lo_sel[2]}}) | (grp_in[3] & {2{rf_lo_sel[3]}}));
    assign lp2_n = ~((grp_in[4] & {2{rf_lo_sel[4]}}) | (grp_in[5] & {2{rf_lo_sel[5]}}));
    assign lp3_n = ~((grp_in[6] & {2{rf_lo_sel[6]}}) | (grp_in[7] & {2{rf_lo_sel[7]}}));
    assign lq0   = ~(lp0_n & lp1_n);
    assign lq1   = ~(lp2_n & lp3_n);
    assign grp_lo_n[hi] = ~(lq0 | lq1);
  end
  assign hp0        = ~((grp_lo_n[0] | {2{hi_sel_n[0]}}) & (grp_lo_n[1] | {2{hi_sel_n[1]}}));
  assign hp1        = ~((grp_lo_n[2] | {2{hi_sel_n[2]}}) & (grp_lo_n[3] | {2{hi_sel_n[3]}}));
  assign hp2        = ~((grp_lo_n[4] | {2{hi_sel_n[4]}}) & (grp_lo_n[5] | {2{hi_sel_n[5]}}));
  assign hp3        = ~((grp_lo_n[6] | {2{hi_sel_n[6]}}) & (grp_lo_n[7] | {2{hi_sel_n[7]}}));
  assign lo_half0_n = ~(hp0 | hp1);
  assign lo_half1_n = ~(hp2 | hp3);
  assign dut_lo_out = ~(lo_half0_n & lo_half1_n);

  logic hhp0_n, hhp1_n, hhp2_n, hhp3_n, hhq0, hhq1, hi_pool_n, sext_one_n, dut_hi_final;
  assign hhp0_n       = ~((ref_hgrp[0][0] & rf_h1_oh8[0]) | (ref_hgrp[1][0] & rf_h1_oh8[1]));
  assign hhp1_n       = ~((ref_hgrp[2][0] & rf_h1_oh8[2]) | (ref_hgrp[3][0] & rf_h1_oh8[3]));
  assign hhp2_n       = ~((ref_hgrp[4][0] & rf_h1_oh8[4]) | (ref_hgrp[5][0] & rf_h1_oh8[5]));
  assign hhp3_n       = ~((ref_hgrp[6][0] & rf_h1_oh8[6]) | (ref_hgrp[7][0] & rf_h1_oh8[7]));
  assign hhq0         = ~(hhp0_n & hhp1_n);
  assign hhq1         = ~(hhp2_n & hhp3_n);
  assign hi_pool_n    = ~(hhq0 | hhq1);
  assign sext_one_n   = ~(!rf_rd_hi_valid && dut_lo_out[1]);
  assign dut_hi_final = ~(hi_pool_n & sext_one_n);

  logic err_regfile_rd;
  assign err_regfile_rd = (dut_lo_out != ref_lo_out) || (dut_hi_final != ref_hi_final);

  assign assume_ok = rf_sel_bank_ok;
  assign trigger   = assume_ok && (err_ld_box || err_bypass || err_regfile_rd);
endmodule
`default_nettype wire
