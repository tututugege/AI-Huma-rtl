// Ref: back-end/Exu/Exu.cpp  Exu::seq / Exu::ready (ISS -> RR pipeline register, Wall #2)
`default_nettype none

// ISS -> RR pipeline stage register + pre-registered INT/FP PRF bank-arb qualifiers.
// Wave 12 P1-6:
//   - Wraps 80 synthesis-dead SVA-only src*_lsubyp/wbbyp FFs inside `ifndef SYNTHESIS.
//   - Prunes 30 duplicate/unused bank-arb FFs (10 fp_b_uniq_q duplicates on non-dup lanes {0,3,6,8,9},
//     10 fp_rf_req_valid_q derived from fp_b_valid_q[0]|fp_b_valid_q[1], 8 bank_oh_q[12,17] + 2 rf_req_valid_q[12,17]
//     aliased from int_b_uniq_q[b][12,17]).
//   - Pre-registers agu_dup_cmp_q[10] and std_dup_cmp_q (full 8b preg compare + rf_req_valid_d) so
//     prf_bank_arb eliminates 10x 4-wide bank dot products in RR.
module iss_rr_reg
  import ttg_cfg_pkg::*;
  import isu_pkg::isu_uop_t;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter int N_INT_RD  = 2 * ALU_NUM + LSU_AGU_COUNT + LSU_SDU_COUNT,
  parameter int N_AGU_EQ  = (LSU_AGU_COUNT > 1) ? (LSU_AGU_COUNT * (LSU_AGU_COUNT - 1) / 2) : 1,
  parameter int N_FP_RD   = 10,
  parameter int N_FP_DUP  = 7,
  parameter int FP_WB_D_N = 9
) (
  input  logic                        clk,
  input  logic                        rst_n,
  input  logic                        flush,
  input  logic                        mispred,
  input  logic [ROB_IDX_WIDTH-1:0]    dec_rob_idx,
  input  logic                        dec_rob_flag,
  input  logic [LSU_LDU_COUNT-1:0]    cancel_valid,
  input  logic [ISSUE_WIDTH-1:0]      iss_valid,
  input  isu_uop_t                    iss_uop         [ISSUE_WIDTH],
  input  logic [ALU_NUM-1:0]          iss_src1_byp    [ISSUE_WIDTH],
  input  logic [ALU_NUM-1:0]          iss_src2_byp    [ISSUE_WIDTH],
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: non-INT/non-FP lanes unused under SYNTHESIS
  input  logic [ISSUE_WIDTH-1:0]      iss_src1_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src2_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src3_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src1_wbbyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src2_wbbyp,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [LSU_LDU_COUNT-1:0]    iss_spec_mask   [ISSUE_WIDTH],
  // Pure-EX next-cycle FP WB & FDIV live bypass tags (0 ttg_rob_younger: iss_valid==0 on flush/mispred!)
  input  logic [FP_WB_D_N-1:0]        wb_fp_d_valid,
  input  logic [$clog2(FPRF_NUM)-1:0] wb_fp_d_preg    [FP_WB_D_N],
  input  logic                        fdiv_byp_next_v,
  input  logic [$clog2(FPRF_NUM)-1:0] fdiv_byp_next_preg,
  output logic [ISSUE_WIDTH-1:0]      rr_raw_valid,
  output logic [ISSUE_WIDTH-1:0]      rr_valid,
  output isu_uop_t                    rr_uop          [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]          rr_src1_byp     [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]          rr_src2_byp     [ISSUE_WIDTH],
  output logic [ISSUE_WIDTH-1:0]      rr_src1_lsubyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src2_lsubyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src3_lsubyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src1_wbbyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src2_wbbyp,
  output logic [N_INT_RD-1:0]         rr_rf_req_valid,
  output logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0] rr_bank_oh,
  output logic [ALU_NUM-1:0]          rr_pair_eq,
  output logic [N_AGU_EQ-1:0]         rr_agu_dup_cmp,
  output logic                        rr_std_dup_cmp,
  output logic [PRF_BANK_NUM-1:0][N_INT_RD-1:2*ALU_NUM] rr_int_b_uniq,
  output logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p1,
  output logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p2,
  output logic [N_FP_RD-1:0]          rr_fp_rf_req_valid,
  output logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0] rr_fp_b_valid,
  output logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0] rr_fp_b_uniq,
  output logic [N_FP_DUP-1:0]         rr_fp_dup_cmp
);

  localparam int INT_W   = $clog2(PRF_NUM);
  localparam int BANK_W  = $clog2(PRF_BANK_NUM);
  localparam int FP_W    = $clog2(FPRF_NUM);
  localparam int FP_RB_W = $clog2(FPRF_RD_BANK_NUM);
  localparam int R_AGU0  = 2 * ALU_NUM;
  localparam int P_STD0  = IQ_STD_PORT_BASE;
  localparam int P_STD1  = IQ_STD_PORT_BASE + 1;
  localparam int R_STD0  = 2 * ALU_NUM + LSU_AGU_COUNT;
  localparam int R_STD1  = R_STD0 + 1;

`ifndef SYNTHESIS
  if (ALU_NUM != 6 || LSU_AGU_COUNT != 5 || LSU_SDU_COUNT != 2 ||
      N_INT_RD != 19 || N_FP_RD != 10 || N_FP_DUP != 7 ||
      (PRF_NUM != (1 << INT_W)) || (FP_TAG_BASE != PRF_NUM) ||
      (PRF_IDX_WIDTH != INT_W + 1) || (FPRF_NUM > (1 << FP_W)) ||
      (PRF_BANK_NUM != (1 << BANK_W)) || (FPRF_RD_BANK_NUM != 2)) begin : g_cfg_chk
    $error("iss_rr_reg: requires 6 ALU / 5 AGU / 2 STD, 4B INT + 2B FP, FP_TAG_BASE == PRF_NUM == 2^INT_W");
  end
`endif

  function automatic int pair_port(int k);
    return (k < 2) ? (IQ_BR_PORT_BASE + k) : (k - 2);
  endfunction

  function automatic logic rf_req_qual(
    input logic                     v,
    input logic                     en,
    input logic [PRF_IDX_WIDTH-1:0] preg,
    input logic [ALU_NUM-1:0]       byp,
    input logic                     lsubyp,
    input logic                     wbbyp
  );
    return v && en && !preg[PRF_IDX_WIDTH-1] && (|preg[INT_W-1:0]) &&
           !(|byp) && !lsubyp && !wbbyp;
  endfunction

  function automatic logic [PRF_BANK_NUM-1:0] dec_bank_oh(input logic [BANK_W-1:0] b);
    logic [PRF_BANK_NUM-1:0] oh;
    for (int j = 0; j < PRF_BANK_NUM; j++) oh[j] = (b == BANK_W'(j));
    return oh;
  endfunction

  logic [ISSUE_WIDTH-1:0]   valid_q, valid_d, rr_live;
  isu_uop_t                 uop_q       [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       src1_byp_q  [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]       src2_byp_q  [ISSUE_WIDTH];
  logic [LSU_LDU_COUNT-1:0] spec_mask_q [ISSUE_WIDTH];
`ifndef SYNTHESIS
  logic [ISSUE_WIDTH-1:0]   src1_lsubyp_q, src2_lsubyp_q, src3_lsubyp_q;
  logic [ISSUE_WIDTH-1:0]   src1_wbbyp_q, src2_wbbyp_q;
`endif

  // Compact pre-registered INT & FP PRF bank-arb qualifiers (pure FFs at t=0; 30 duplicate FFs pruned)
  logic [N_INT_RD-1:0]                            rf_req_valid_d;
  logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0]          bank_oh_d;
  logic [ALU_NUM-1:0]                             pair_eq_q, pair_eq_d;
  logic [N_AGU_EQ-1:0]                            agu_dup_cmp_q, agu_dup_cmp_d;
  logic                                           std_dup_cmp_q, std_dup_cmp_d;
  logic [PRF_BANK_NUM-1:0][N_INT_RD-1:2*ALU_NUM]  int_b_uniq_q, int_b_uniq_d;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]           int_pr_p1_q, int_pr_p1_d;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]           int_pr_p2_q, int_pr_p2_d;
  // Exclude R_AGU0 (12) and R_STD0 (17) from rf_req_valid_q & bank_oh_q (aliased from int_b_uniq_q)
  logic [16:0]                                    rf_req_valid_comp_q;
  logic [16:0][PRF_BANK_NUM-1:0]                  bank_oh_comp_q;
  // Exclude r in {0,3,6,8,9} from fp_b_uniq_q (aliased from fp_b_valid_q); derive fp_rf_req_valid from fp_b_valid_q
  logic [N_FP_RD-1:0]                             fp_rf_req_valid_d;
  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0]       fp_b_valid_q, fp_b_valid_d;
  logic [FPRF_RD_BANK_NUM-1:0][4:0]               fp_b_uniq_dup_q, fp_b_uniq_dup_d;
  logic [N_FP_DUP-1:0]                            fp_dup_cmp_q, fp_dup_cmp_d;

  // Compact index map for 17 stored INT rf_req_valid / bank_oh entries (skips R_AGU0=12 and R_STD0=17)
  function automatic int int_comp_idx(int r);
    if (r < R_AGU0) return r;         // 0..11  -> 0..11
    if (r < R_STD0) return r - 1;     // 13..16 -> 12..15
    return 16;                        // 18     -> 16
  endfunction

  always_comb begin
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      valid_d[p] = iss_valid[p];
      rr_live[p] = !flush && valid_q[p] &&
                   !(mispred && ttg_rob_younger(uop_q[p].rob_idx, uop_q[p].rob_flag,
                                                dec_rob_idx, dec_rob_flag));
      rr_raw_valid[p] = valid_q[p];
      rr_valid[p]     = rr_live[p] && !(|(spec_mask_q[p] & cancel_valid));
      rr_uop[p]       = uop_q[p];
      rr_src1_byp[p]  = src1_byp_q[p];
      rr_src2_byp[p]  = src2_byp_q[p];
`ifndef SYNTHESIS
      rr_src1_lsubyp[p] = src1_lsubyp_q[p];
      rr_src2_lsubyp[p] = src2_lsubyp_q[p];
      rr_src3_lsubyp[p] = src3_lsubyp_q[p];
      rr_src1_wbbyp[p]  = src1_wbbyp_q[p];
      rr_src2_wbbyp[p]  = src2_wbbyp_q[p];
`else
      rr_src1_lsubyp[p] = 1'b0;
      rr_src2_lsubyp[p] = 1'b0;
      rr_src3_lsubyp[p] = 1'b0;
      rr_src1_wbbyp[p]  = 1'b0;
      rr_src2_wbbyp[p]  = 1'b0;
`endif
    end

    // Reconstruct full 19-entry INT qualifiers from compact FFs + int_b_uniq_q
    for (int r = 0; r < N_INT_RD; r++) begin
      if (r == R_AGU0 || r == R_STD0) begin
        logic [PRF_BANK_NUM-1:0] u_oh;
        for (int b = 0; b < PRF_BANK_NUM; b++) u_oh[b] = int_b_uniq_q[b][r];
        rr_bank_oh[r]      = u_oh;
        rr_rf_req_valid[r] = |u_oh;
      end else begin
        rr_bank_oh[r]      = bank_oh_comp_q[int_comp_idx(r)];
        rr_rf_req_valid[r] = rf_req_valid_comp_q[int_comp_idx(r)];
      end
    end

    rr_pair_eq     = pair_eq_q;
    rr_agu_dup_cmp = agu_dup_cmp_q;
    rr_std_dup_cmp = std_dup_cmp_q;
    rr_int_b_uniq  = int_b_uniq_q;
    rr_int_pr_p1   = int_pr_p1_q;
    rr_int_pr_p2   = int_pr_p2_q;

    // Reconstruct full 10-entry FP qualifiers from compact FFs (0 extra timing delay on critical path)
    rr_fp_b_valid = fp_b_valid_q;
    for (int r = 0; r < N_FP_RD; r++) begin
      rr_fp_rf_req_valid[r] = fp_b_valid_q[0][r] | fp_b_valid_q[1][r];
    end
    for (int b = 0; b < FPRF_RD_BANK_NUM; b++) begin
      rr_fp_b_uniq[b][0] = fp_b_valid_q[b][0];
      rr_fp_b_uniq[b][1] = fp_b_uniq_dup_q[b][0];
      rr_fp_b_uniq[b][2] = fp_b_uniq_dup_q[b][1];
      rr_fp_b_uniq[b][3] = fp_b_valid_q[b][3];
      rr_fp_b_uniq[b][4] = fp_b_uniq_dup_q[b][2];
      rr_fp_b_uniq[b][5] = fp_b_uniq_dup_q[b][3];
      rr_fp_b_uniq[b][6] = fp_b_valid_q[b][6];
      rr_fp_b_uniq[b][7] = fp_b_uniq_dup_q[b][4];
      rr_fp_b_uniq[b][8] = fp_b_valid_q[b][8];
      rr_fp_b_uniq[b][9] = fp_b_valid_q[b][9];
    end
    rr_fp_dup_cmp = fp_dup_cmp_q;
  end

  // Requestors 0..11: Port 4, Port 5, Port 0..3 (src1, src2)
  for (genvar k = 0; k < ALU_NUM; k++) begin : g_pair
    localparam int P = pair_port(k);
    assign rf_req_valid_d[2*k]     = rf_req_qual(valid_d[P], iss_uop[P].src1_en, iss_uop[P].src1_preg,
                                                 iss_src1_byp[P], iss_src1_lsubyp[P], iss_src1_wbbyp[P]);
    assign rf_req_valid_d[2*k + 1] = rf_req_qual(valid_d[P], iss_uop[P].src2_en, iss_uop[P].src2_preg,
                                                 iss_src2_byp[P], iss_src2_lsubyp[P], iss_src2_wbbyp[P]);
    assign bank_oh_d[2*k]          = dec_bank_oh(iss_uop[P].src1_preg[BANK_W-1:0]);
    assign bank_oh_d[2*k + 1]      = dec_bank_oh(iss_uop[P].src2_preg[BANK_W-1:0]);
    assign pair_eq_d[k]            = (iss_uop[P].src1_preg[INT_W-1:0] == iss_uop[P].src2_preg[INT_W-1:0]);
  end

  // Requestors 12..16: AGU Port 6..10 (src1) + full 8b pre-qualified intra-AGU dup compares
  for (genvar a = 0; a < LSU_AGU_COUNT; a++) begin : g_agu
    localparam int P = IQ_AGU_PORT_BASE + a;
    localparam int R = 2 * ALU_NUM + a;
    assign rf_req_valid_d[R] = rf_req_qual(valid_d[P], iss_uop[P].src1_en, iss_uop[P].src1_preg,
                                           iss_src1_byp[P], iss_src1_lsubyp[P], iss_src1_wbbyp[P]);
    assign bank_oh_d[R]      = dec_bank_oh(iss_uop[P].src1_preg[BANK_W-1:0]);
  end
  for (genvar a = 1; a < LSU_AGU_COUNT; a++) begin : g_agu_dup
    localparam int A_OFF = a * (a - 1) / 2;
    for (genvar m = 0; m < a; m++) begin : g_m
      assign agu_dup_cmp_d[A_OFF + m] =
        rf_req_valid_d[2*ALU_NUM + m] &&
        (iss_uop[IQ_AGU_PORT_BASE + m].src1_preg[INT_W-1:0] ==
         iss_uop[IQ_AGU_PORT_BASE + a].src1_preg[INT_W-1:0]);
    end
  end

  // Requestors 17..18: STD0 (src2) & STD1 (src2) + pre-qualified intra-STD dup compare
  assign rf_req_valid_d[R_STD0] = rf_req_qual(valid_d[P_STD0], iss_uop[P_STD0].src2_en, iss_uop[P_STD0].src2_preg,
                                              iss_src2_byp[P_STD0], iss_src2_lsubyp[P_STD0], iss_src2_wbbyp[P_STD0]);
  assign bank_oh_d[R_STD0]      = dec_bank_oh(iss_uop[P_STD0].src2_preg[BANK_W-1:0]);
  assign rf_req_valid_d[R_STD1] = rf_req_qual(valid_d[P_STD1], iss_uop[P_STD1].src2_en, iss_uop[P_STD1].src2_preg,
                                              iss_src2_byp[P_STD1], iss_src2_lsubyp[P_STD1], iss_src2_wbbyp[P_STD1]);
  assign bank_oh_d[R_STD1]      = dec_bank_oh(iss_uop[P_STD1].src2_preg[BANK_W-1:0]);
  assign std_dup_cmp_d          = rf_req_valid_d[R_STD0] &&
                                  (iss_uop[P_STD0].src2_preg[INT_W-1:0] == iss_uop[P_STD1].src2_preg[INT_W-1:0]);

  // Pre-register bank-local ALU pair thermometer-0 & AGU/STD is_unique (0-gate u_bank_arb entry!)
  for (genvar b = 0; b < PRF_BANK_NUM; b++) begin : g_int_bpre
    for (genvar kp = 0; kp < ALU_NUM; kp++) begin : g_kp
      logic b0, b1;
      assign b0                 = rf_req_valid_d[2*kp]     & bank_oh_d[2*kp][b];
      assign b1                 = rf_req_valid_d[2*kp + 1] & bank_oh_d[2*kp + 1][b];
      assign int_pr_p1_d[b][kp] = b0 | b1;
      assign int_pr_p2_d[b][kp] = b0 & b1 & ~pair_eq_d[kp];
    end
    for (genvar a = 0; a < LSU_AGU_COUNT; a++) begin : g_agu_u
      localparam int R = 2 * ALU_NUM + a;
      logic br_a;
      assign br_a = rf_req_valid_d[R] & bank_oh_d[R][b];
      if (a == 0) begin : g_a0
        assign int_b_uniq_d[b][R] = br_a;
      end else begin : g_an
        localparam int A_OFF = a * (a - 1) / 2;
        assign int_b_uniq_d[b][R] = br_a & ~(|agu_dup_cmp_d[A_OFF +: a]);
      end
    end
    assign int_b_uniq_d[b][R_STD0] = rf_req_valid_d[R_STD0] & bank_oh_d[R_STD0][b];
    assign int_b_uniq_d[b][R_STD1] = rf_req_valid_d[R_STD1] & bank_oh_d[R_STD1][b] & ~std_dup_cmp_d;
  end

  // FP PRF pre-registered qualifiers (0 ttg_rob_younger: iss_valid==0 on flush/mispred!)
  logic [N_FP_RD-1:0]       fp_raw_v_d, fp_en_d, fp_lsub_d, fp_base_v_d, fp_no_byp_d;
  logic [PRF_IDX_WIDTH-1:0] fp_preg_d [N_FP_RD];

  assign fp_raw_v_d[0] = valid_d[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v_d[1] = valid_d[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v_d[2] = valid_d[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v_d[3] = valid_d[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v_d[4] = valid_d[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v_d[5] = valid_d[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v_d[6] = valid_d[IQ_FP_PORT_BASE + 2];
  assign fp_raw_v_d[7] = valid_d[IQ_FP_PORT_BASE + 2];
  assign fp_raw_v_d[8] = valid_d[P_STD0];
  assign fp_raw_v_d[9] = valid_d[P_STD1];

  assign fp_en_d[0] = iss_uop[IQ_FP_PORT_BASE + 0].src1_en && iss_uop[IQ_FP_PORT_BASE + 0].src1_fp;
  assign fp_en_d[1] = iss_uop[IQ_FP_PORT_BASE + 0].src2_en && iss_uop[IQ_FP_PORT_BASE + 0].src2_fp;
  assign fp_en_d[2] = iss_uop[IQ_FP_PORT_BASE + 0].src3_en;
  assign fp_en_d[3] = iss_uop[IQ_FP_PORT_BASE + 1].src1_en && iss_uop[IQ_FP_PORT_BASE + 1].src1_fp;
  assign fp_en_d[4] = iss_uop[IQ_FP_PORT_BASE + 1].src2_en && iss_uop[IQ_FP_PORT_BASE + 1].src2_fp;
  assign fp_en_d[5] = iss_uop[IQ_FP_PORT_BASE + 1].src3_en;
  assign fp_en_d[6] = iss_uop[IQ_FP_PORT_BASE + 2].src1_en && iss_uop[IQ_FP_PORT_BASE + 2].src1_fp;
  assign fp_en_d[7] = iss_uop[IQ_FP_PORT_BASE + 2].src2_en && iss_uop[IQ_FP_PORT_BASE + 2].src2_fp;
  assign fp_en_d[8] = iss_uop[P_STD0].src2_en && iss_uop[P_STD0].src2_fp;
  assign fp_en_d[9] = iss_uop[P_STD1].src2_en && iss_uop[P_STD1].src2_fp;

  assign fp_lsub_d[0] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsub_d[1] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsub_d[2] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsub_d[3] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsub_d[4] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsub_d[5] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsub_d[6] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 2];
  assign fp_lsub_d[7] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 2];
  assign fp_lsub_d[8] = iss_src2_lsubyp[P_STD0];
  assign fp_lsub_d[9] = iss_src2_lsubyp[P_STD1];

  assign fp_preg_d[0] = iss_uop[IQ_FP_PORT_BASE + 0].src1_preg;
  assign fp_preg_d[1] = iss_uop[IQ_FP_PORT_BASE + 0].src2_preg;
  assign fp_preg_d[2] = iss_uop[IQ_FP_PORT_BASE + 0].src3_preg;
  assign fp_preg_d[3] = iss_uop[IQ_FP_PORT_BASE + 1].src1_preg;
  assign fp_preg_d[4] = iss_uop[IQ_FP_PORT_BASE + 1].src2_preg;
  assign fp_preg_d[5] = iss_uop[IQ_FP_PORT_BASE + 1].src3_preg;
  assign fp_preg_d[6] = iss_uop[IQ_FP_PORT_BASE + 2].src1_preg;
  assign fp_preg_d[7] = iss_uop[IQ_FP_PORT_BASE + 2].src2_preg;
  assign fp_preg_d[8] = iss_uop[P_STD0].src2_preg;
  assign fp_preg_d[9] = iss_uop[P_STD1].src2_preg;

  for (genvar r = 0; r < N_FP_RD; r++) begin : g_fp_qual
    logic               in_fp_d;
    logic [FP_WB_D_N:0] byp_hit_d;
    assign in_fp_d        = (fp_preg_d[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                            (fp_preg_d[r] < PRF_IDX_WIDTH'(TAG_NUM));
    assign fp_base_v_d[r] = fp_raw_v_d[r] && fp_en_d[r] && in_fp_d && !fp_lsub_d[r];
    for (genvar k = 0; k < FP_WB_D_N; k++) begin : g_wb_cmp
      assign byp_hit_d[k] = wb_fp_d_valid[k] && (fp_preg_d[r][FP_W-1:0] == wb_fp_d_preg[k]);
    end
    assign byp_hit_d[FP_WB_D_N] = fdiv_byp_next_v && (fp_preg_d[r][FP_W-1:0] == fdiv_byp_next_preg);
    assign fp_no_byp_d[r]       = !(|byp_hit_d);
    assign fp_rf_req_valid_d[r] = fp_base_v_d[r] && fp_no_byp_d[r];
  end

  assign fp_dup_cmp_d[0] = fp_base_v_d[0] && (fp_preg_d[0][FP_W-1:0] == fp_preg_d[1][FP_W-1:0]);
  assign fp_dup_cmp_d[1] = fp_base_v_d[0] && (fp_preg_d[0][FP_W-1:0] == fp_preg_d[2][FP_W-1:0]);
  assign fp_dup_cmp_d[2] = fp_base_v_d[1] && (fp_preg_d[1][FP_W-1:0] == fp_preg_d[2][FP_W-1:0]);
  assign fp_dup_cmp_d[3] = fp_base_v_d[3] && (fp_preg_d[3][FP_W-1:0] == fp_preg_d[4][FP_W-1:0]);
  assign fp_dup_cmp_d[4] = fp_base_v_d[3] && (fp_preg_d[3][FP_W-1:0] == fp_preg_d[5][FP_W-1:0]);
  assign fp_dup_cmp_d[5] = fp_base_v_d[4] && (fp_preg_d[4][FP_W-1:0] == fp_preg_d[5][FP_W-1:0]);
  assign fp_dup_cmp_d[6] = fp_base_v_d[6] && (fp_preg_d[6][FP_W-1:0] == fp_preg_d[7][FP_W-1:0]);

  for (genvar b = 0; b < FPRF_RD_BANK_NUM; b++) begin : g_fp_rb
    for (genvar r = 0; r < N_FP_RD; r++) begin : g_r
      assign fp_b_valid_d[b][r] = fp_rf_req_valid_d[r] && (fp_preg_d[r][FP_RB_W-1:0] == FP_RB_W'(b));
    end
    assign fp_b_uniq_dup_d[b][0] = fp_b_valid_d[b][1] && !fp_dup_cmp_d[0];
    assign fp_b_uniq_dup_d[b][1] = fp_b_valid_d[b][2] && !(fp_dup_cmp_d[1] | fp_dup_cmp_d[2]);
    assign fp_b_uniq_dup_d[b][2] = fp_b_valid_d[b][4] && !fp_dup_cmp_d[3];
    assign fp_b_uniq_dup_d[b][3] = fp_b_valid_d[b][5] && !(fp_dup_cmp_d[4] | fp_dup_cmp_d[5]);
    assign fp_b_uniq_dup_d[b][4] = fp_b_valid_d[b][7] && !fp_dup_cmp_d[6];
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q             <= '0;
`ifndef SYNTHESIS
      src1_lsubyp_q       <= '0;
      src2_lsubyp_q       <= '0;
      src3_lsubyp_q       <= '0;
      src1_wbbyp_q        <= '0;
      src2_wbbyp_q        <= '0;
`endif
      rf_req_valid_comp_q <= '0;
      pair_eq_q           <= '0;
      agu_dup_cmp_q       <= '0;
      std_dup_cmp_q       <= 1'b0;
      int_b_uniq_q        <= '0;
      int_pr_p1_q         <= '0;
      int_pr_p2_q         <= '0;
      fp_b_valid_q        <= '0;
      fp_b_uniq_dup_q     <= '0;
      fp_dup_cmp_q        <= '0;
      for (int c = 0; c < 17; c++) bank_oh_comp_q[c] <= PRF_BANK_NUM'(1);
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        uop_q[p]       <= '0;
        src1_byp_q[p]  <= '0;
        src2_byp_q[p]  <= '0;
        spec_mask_q[p] <= '0;
      end
    end else begin
      valid_q         <= valid_d;
      pair_eq_q       <= pair_eq_d;
      agu_dup_cmp_q   <= agu_dup_cmp_d;
      std_dup_cmp_q   <= std_dup_cmp_d;
      int_b_uniq_q    <= int_b_uniq_d;
      int_pr_p1_q     <= int_pr_p1_d;
      int_pr_p2_q     <= int_pr_p2_d;
      fp_b_valid_q    <= fp_b_valid_d;
      fp_b_uniq_dup_q <= fp_b_uniq_dup_d;
      fp_dup_cmp_q    <= fp_dup_cmp_d;
      for (int r = 0; r < N_INT_RD; r++) begin
        if (r != R_AGU0 && r != R_STD0) begin
          rf_req_valid_comp_q[int_comp_idx(r)] <= rf_req_valid_d[r];
          bank_oh_comp_q[int_comp_idx(r)]      <= bank_oh_d[r];
        end
      end
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        if (valid_d[p]) begin
          uop_q[p]       <= iss_uop[p];
          src1_byp_q[p]  <= iss_src1_byp[p];
          src2_byp_q[p]  <= iss_src2_byp[p];
          spec_mask_q[p] <= iss_spec_mask[p];
`ifndef SYNTHESIS
          src1_lsubyp_q[p] <= iss_src1_lsubyp[p];
          src2_lsubyp_q[p] <= iss_src2_lsubyp[p];
          src3_lsubyp_q[p] <= iss_src3_lsubyp[p];
          src1_wbbyp_q[p]  <= iss_src1_wbbyp[p];
          src2_wbbyp_q[p]  <= iss_src2_wbbyp[p];
`endif
        end else if (flush) begin
          spec_mask_q[p] <= '0;
        end
      end
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert (!((flush || mispred) && (|iss_valid)))
      else $error("iss_rr_reg: iss_valid=%b nonzero during flush=%0b mispred=%0b", iss_valid, flush, mispred);
  end
`endif

endmodule

`default_nettype wire
