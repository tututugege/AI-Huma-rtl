// Ref: back-end/Exu/Exu.cpp  Exu::seq / Exu::ready (ISS -> RR pipeline register, Wall #2)
`default_nettype none

module iss_rr_reg
  import ttg_cfg_pkg::*;
  import isu_pkg::isu_uop_t;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter int N_INT_RD   = 2 * ALU_NUM + LSU_AGU_COUNT + LSU_SDU_COUNT,
  parameter int N_FP_RD    = 10,
  parameter int FP_WB_D_N  = 9,
  parameter int FP_W       = $clog2(FPRF_NUM),
  parameter int FP_RD_TOT  = FPRF_RD_BANK_NUM * FPRF_RD_BANK_PORTS,
  parameter int FP_RD_LO_N = 8,
  parameter int FP_RD_HI_N = ((FPRF_NUM / FPRF_RD_BANK_NUM) + FP_RD_LO_N - 1) / FP_RD_LO_N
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
  input  logic [ISSUE_WIDTH-1:0]      iss_src1_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src2_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src3_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src1_wbbyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src2_wbbyp,
  input  logic [LSU_LDU_COUNT-1:0]    iss_spec_mask   [ISSUE_WIDTH],
  // EXP-121: next-cycle FP WB stage & live FDIV bypass for ISS pre-arbitrated 2B x 4R FP read
  input  logic [FP_WB_D_N-1:0]        wb_fp_d_valid,
  input  logic [FP_W-1:0]             wb_fp_d_preg    [FP_WB_D_N],
  input  logic                        fdiv_byp_next_v,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: upper bit [8] is always 1 when fdiv_byp_next_v == 1
  input  logic [PRF_IDX_WIDTH-1:0]    fdiv_byp_next_preg,
  /* verilator lint_on UNUSEDSIGNAL */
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
  output logic                        rr_std0_borrow,
  // Registered ISS pre-arbitrated 2B x 4R FP PRF read wordlines, selects & pure-FF cancels
  output logic [FP_RD_TOT*FP_RD_LO_N-1:0]       rr_fp_bank_rd_lo,
  output logic [FP_RD_TOT*FP_RD_HI_N-1:0]       rr_fp_bank_rd_hi,
  output logic [FP_RD_TOT-1:0]                  rr_fp_rd_sel       [N_FP_RD],
  output logic [ISSUE_WIDTH-1:IQ_STD_PORT_BASE] rr_fp_rf_cancel,
  output logic [N_FP_RD-1:0]                    rr_fp_rf_req_valid
);

  localparam int INT_W  = $clog2(PRF_NUM);
  localparam int BANK_W = $clog2(PRF_BANK_NUM);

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

  logic [ISSUE_WIDTH-1:0]             valid_q, valid_d, rr_live;
  isu_uop_t                           uop_q       [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]                 src1_byp_q  [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]                 src2_byp_q  [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]             src1_lsubyp_q, src2_lsubyp_q, src3_lsubyp_q;
  logic [ISSUE_WIDTH-1:0]             src1_wbbyp_q, src2_wbbyp_q;
  logic [LSU_LDU_COUNT-1:0]           spec_mask_q [ISSUE_WIDTH];

  // W7-C: pre-registered INT PRF bank-arb qualifiers (pure FFs at t=0 for u_prf/u_bank_arb)
  logic [N_INT_RD-1:0]                      rf_req_valid_q, rf_req_valid_d;
  logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0]    bank_oh_q, bank_oh_d;
  logic [ALU_NUM-1:0]                       pair_eq_q, pair_eq_d;
  logic                                     std0_borrow_q, std0_borrow_d;

  // EXP-121: ISS pre-arbitrated 2B x 4R FP PRF read outputs registered into RR
  logic [N_FP_RD-1:0]                       fp_req_valid_d, fp_req_valid_q;
  logic [FP_W-1:0]                          fp_req_preg_d [N_FP_RD];
  logic [FP_RD_TOT*FP_RD_LO_N-1:0]          fp_bank_rd_lo_d, fp_bank_rd_lo_q;
  logic [FP_RD_TOT*FP_RD_HI_N-1:0]          fp_bank_rd_hi_d, fp_bank_rd_hi_q;
  logic [FP_RD_TOT-1:0]                     fp_rd_sel_d [N_FP_RD];
  logic [FP_RD_TOT-1:0]                     fp_rd_sel_q [N_FP_RD];
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: fp_req_ok_d[3:0] are const 1 (K=4)
  logic [N_FP_RD-1:0]                       fp_req_ok_d;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [ISSUE_WIDTH-1:IQ_STD_PORT_BASE]    fp_rf_cancel_d, fp_rf_cancel_q;

  always_comb begin
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      valid_d[p] = !flush && iss_valid[p] &&
                   !(mispred && ttg_rob_younger(iss_uop[p].rob_idx, iss_uop[p].rob_flag,
                                                dec_rob_idx, dec_rob_flag));
      rr_live[p] = !flush && valid_q[p] &&
                   !(mispred && ttg_rob_younger(uop_q[p].rob_idx, uop_q[p].rob_flag,
                                                dec_rob_idx, dec_rob_flag));
      rr_raw_valid[p]   = valid_q[p];
      rr_valid[p]       = rr_live[p] && !(|(spec_mask_q[p] & cancel_valid));
      rr_uop[p]         = uop_q[p];
      rr_src1_byp[p]    = src1_byp_q[p];
      rr_src2_byp[p]    = src2_byp_q[p];
      rr_src1_lsubyp[p] = src1_lsubyp_q[p];
      rr_src2_lsubyp[p] = src2_lsubyp_q[p];
      rr_src3_lsubyp[p] = src3_lsubyp_q[p];
      rr_src1_wbbyp[p]  = src1_wbbyp_q[p];
      rr_src2_wbbyp[p]  = src2_wbbyp_q[p];
    end

    rr_rf_req_valid    = rf_req_valid_q;
    rr_bank_oh         = bank_oh_q;
    rr_pair_eq         = pair_eq_q;
    rr_std0_borrow     = std0_borrow_q;
    rr_fp_bank_rd_lo   = fp_bank_rd_lo_q;
    rr_fp_bank_rd_hi   = fp_bank_rd_hi_q;
    rr_fp_rd_sel       = fp_rd_sel_q;
    rr_fp_rf_cancel    = fp_rf_cancel_q;
    rr_fp_rf_req_valid = fp_req_valid_q;
  end

  // Requestors 0..2*ALU_NUM-1: Port 4, Port 5, Port 0..3 (src1, src2)
  // Note: pair_eq_q[0..1] (ports 4..5, late 0.98 ns ISS arrival) stay 0 here and compare pure FFs inside u_bank_arb
  // (PRE_PAIR_MASK = 6'b111100) to avoid adding an 8b comparator onto the ISS->RR critical boundary.
  for (genvar k = 0; k < ALU_NUM; k++) begin : g_pair
    localparam int P = pair_port(k);
    assign rf_req_valid_d[2*k]     = rf_req_qual(valid_d[P], iss_uop[P].src1_en, iss_uop[P].src1_preg,
                                                 iss_src1_byp[P], iss_src1_lsubyp[P], iss_src1_wbbyp[P]);
    assign rf_req_valid_d[2*k + 1] = rf_req_qual(valid_d[P], iss_uop[P].src2_en, iss_uop[P].src2_preg,
                                                 iss_src2_byp[P], iss_src2_lsubyp[P], iss_src2_wbbyp[P]);
    assign bank_oh_d[2*k]          = valid_d[P] ? dec_bank_oh(iss_uop[P].src1_preg[BANK_W-1:0]) : bank_oh_q[2*k];
    assign bank_oh_d[2*k + 1]      = valid_d[P] ? dec_bank_oh(iss_uop[P].src2_preg[BANK_W-1:0]) : bank_oh_q[2*k + 1];
    if (k >= 2) begin : g_peq
      assign pair_eq_d[k] = valid_d[P] ? (iss_uop[P].src1_preg[INT_W-1:0] == iss_uop[P].src2_preg[INT_W-1:0])
                                       : pair_eq_q[k];
    end else begin : g_no_peq
      assign pair_eq_d[k] = 1'b0;
    end
  end

  // Requestors 2*ALU_NUM .. 2*ALU_NUM+LSU_AGU_COUNT-1: AGU Port 6..10 (src1)
  for (genvar a = 0; a < LSU_AGU_COUNT; a++) begin : g_agu
    localparam int P = IQ_AGU_PORT_BASE + a;
    localparam int R = 2 * ALU_NUM + a;
    assign rf_req_valid_d[R] = rf_req_qual(valid_d[P], iss_uop[P].src1_en, iss_uop[P].src1_preg,
                                           iss_src1_byp[P], iss_src1_lsubyp[P], iss_src1_wbbyp[P]);
    assign bank_oh_d[R]      = valid_d[P] ? dec_bank_oh(iss_uop[P].src1_preg[BANK_W-1:0]) : bank_oh_q[R];
  end

  // Requestors 2*ALU_NUM+LSU_AGU_COUNT .. +1: STD0 (src2) & STD1 (src2 or STD0 AMO src1)
  localparam int P_STD0 = IQ_STD_PORT_BASE;
  localparam int P_STD1 = IQ_STD_PORT_BASE + 1;
  localparam int R_STD0 = 2 * ALU_NUM + LSU_AGU_COUNT;
  localparam int R_STD1 = R_STD0 + 1;
  assign std0_borrow_d          = valid_d[P_STD0] && iss_uop[P_STD0].src1_en;
  assign rf_req_valid_d[R_STD0] = rf_req_qual(valid_d[P_STD0], iss_uop[P_STD0].src2_en, iss_uop[P_STD0].src2_preg,
                                              iss_src2_byp[P_STD0], iss_src2_lsubyp[P_STD0], iss_src2_wbbyp[P_STD0]);
  assign bank_oh_d[R_STD0]      = valid_d[P_STD0]
                                ? dec_bank_oh(iss_uop[P_STD0].src2_preg[BANK_W-1:0]) : bank_oh_q[R_STD0];
  assign rf_req_valid_d[R_STD1] = std0_borrow_d
                                ? rf_req_qual(1'b1, 1'b1, iss_uop[P_STD0].src1_preg,
                                              iss_src1_byp[P_STD0], iss_src1_lsubyp[P_STD0], iss_src1_wbbyp[P_STD0])
                                : rf_req_qual(valid_d[P_STD1], iss_uop[P_STD1].src2_en, iss_uop[P_STD1].src2_preg,
                                              iss_src2_byp[P_STD1], iss_src2_lsubyp[P_STD1], iss_src2_wbbyp[P_STD1]);
  assign bank_oh_d[R_STD1]      = std0_borrow_d
                                ? dec_bank_oh(iss_uop[P_STD0].src1_preg[BANK_W-1:0])
                                : (valid_d[P_STD1]
                                   ? dec_bank_oh(iss_uop[P_STD1].src2_preg[BANK_W-1:0]) : bank_oh_q[R_STD1]);

  // ---- EXP-121: ISS pre-arbitrated 10R -> 2B x 4R FP PRF read arbitration ----
  // Priority: 0..2 FP0 (Port 13), 3..5 FP1 (Port 14), 6..7 FP2 (Port 15, no fsrc3), 8 STD0, 9 STD1
  logic [N_FP_RD-1:0]       fp_raw_en;
  logic [PRF_IDX_WIDTH-1:0] fp_raw_preg [N_FP_RD];
  logic [N_FP_RD-1:0]       fp_raw_lsubyp;
  always_comb begin
    fp_raw_en[0] = valid_d[IQ_FP_PORT_BASE + 0] &&
                   iss_uop[IQ_FP_PORT_BASE + 0].src1_en && iss_uop[IQ_FP_PORT_BASE + 0].src1_fp;
    fp_raw_en[1] = valid_d[IQ_FP_PORT_BASE + 0] &&
                   iss_uop[IQ_FP_PORT_BASE + 0].src2_en && iss_uop[IQ_FP_PORT_BASE + 0].src2_fp;
    fp_raw_en[2] = valid_d[IQ_FP_PORT_BASE + 0] && iss_uop[IQ_FP_PORT_BASE + 0].src3_en;
    fp_raw_en[3] = valid_d[IQ_FP_PORT_BASE + 1] &&
                   iss_uop[IQ_FP_PORT_BASE + 1].src1_en && iss_uop[IQ_FP_PORT_BASE + 1].src1_fp;
    fp_raw_en[4] = valid_d[IQ_FP_PORT_BASE + 1] &&
                   iss_uop[IQ_FP_PORT_BASE + 1].src2_en && iss_uop[IQ_FP_PORT_BASE + 1].src2_fp;
    fp_raw_en[5] = valid_d[IQ_FP_PORT_BASE + 1] && iss_uop[IQ_FP_PORT_BASE + 1].src3_en;
    fp_raw_en[6] = valid_d[IQ_FP_PORT_BASE + 2] &&
                   iss_uop[IQ_FP_PORT_BASE + 2].src1_en && iss_uop[IQ_FP_PORT_BASE + 2].src1_fp;
    fp_raw_en[7] = valid_d[IQ_FP_PORT_BASE + 2] &&
                   iss_uop[IQ_FP_PORT_BASE + 2].src2_en && iss_uop[IQ_FP_PORT_BASE + 2].src2_fp;
    fp_raw_en[8] = valid_d[IQ_STD_PORT_BASE + 0] &&
                   iss_uop[IQ_STD_PORT_BASE + 0].src2_en && iss_uop[IQ_STD_PORT_BASE + 0].src2_fp;
    fp_raw_en[9] = valid_d[IQ_STD_PORT_BASE + 1] &&
                   iss_uop[IQ_STD_PORT_BASE + 1].src2_en && iss_uop[IQ_STD_PORT_BASE + 1].src2_fp;

    fp_raw_preg[0]   = iss_uop[IQ_FP_PORT_BASE + 0].src1_preg;
    fp_raw_preg[1]   = iss_uop[IQ_FP_PORT_BASE + 0].src2_preg;
    fp_raw_preg[2]   = iss_uop[IQ_FP_PORT_BASE + 0].src3_preg;
    fp_raw_preg[3]   = iss_uop[IQ_FP_PORT_BASE + 1].src1_preg;
    fp_raw_preg[4]   = iss_uop[IQ_FP_PORT_BASE + 1].src2_preg;
    fp_raw_preg[5]   = iss_uop[IQ_FP_PORT_BASE + 1].src3_preg;
    fp_raw_preg[6]   = iss_uop[IQ_FP_PORT_BASE + 2].src1_preg;
    fp_raw_preg[7]   = iss_uop[IQ_FP_PORT_BASE + 2].src2_preg;
    fp_raw_preg[8]   = iss_uop[IQ_STD_PORT_BASE + 0].src2_preg;
    fp_raw_preg[9]   = iss_uop[IQ_STD_PORT_BASE + 1].src2_preg;

    fp_raw_lsubyp[0] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 0];
    fp_raw_lsubyp[1] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 0];
    fp_raw_lsubyp[2] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 0];
    fp_raw_lsubyp[3] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 1];
    fp_raw_lsubyp[4] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 1];
    fp_raw_lsubyp[5] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 1];
    fp_raw_lsubyp[6] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 2];
    fp_raw_lsubyp[7] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 2];
    fp_raw_lsubyp[8] = iss_src2_lsubyp[IQ_STD_PORT_BASE + 0];
    fp_raw_lsubyp[9] = iss_src2_lsubyp[IQ_STD_PORT_BASE + 1];

    for (int r = 0; r < N_FP_RD; r++) begin
      logic wb_hit, fdiv_hit, in_fp;
      in_fp            = (fp_raw_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (fp_raw_preg[r] < PRF_IDX_WIDTH'(TAG_NUM));
      fp_req_preg_d[r] = fp_raw_preg[r][FP_W-1:0];
      wb_hit           = 1'b0;
      for (int k = 0; k < FP_WB_D_N; k++) begin
        if (wb_fp_d_valid[k] && (wb_fp_d_preg[k] == fp_req_preg_d[r])) wb_hit = 1'b1;
      end
      fdiv_hit          = fdiv_byp_next_v && (fdiv_byp_next_preg[FP_W-1:0] == fp_req_preg_d[r]);
      fp_req_valid_d[r] = fp_raw_en[r] && in_fp && !wb_hit && !fp_raw_lsubyp[r] && !fdiv_hit;
    end
  end

  prf_fp_bank_arb #(
    .NREQ  (N_FP_RD),
    .NBANK (FPRF_RD_BANK_NUM),
    .K     (FPRF_RD_BANK_PORTS),
    .FP_N  (FPRF_NUM)
  ) u_fp_bank_arb (
    .req_valid  (fp_req_valid_d),
    .req_preg   (fp_req_preg_d),
    .bank_rd_lo (fp_bank_rd_lo_d),
    .bank_rd_hi (fp_bank_rd_hi_d),
    .rd_sel     (fp_rd_sel_d),
    .req_ok     (fp_req_ok_d)
  );

  assign fp_rf_cancel_d[IQ_STD_PORT_BASE + 0] = !fp_req_ok_d[8];
  assign fp_rf_cancel_d[IQ_STD_PORT_BASE + 1] = !fp_req_ok_d[9];
  assign fp_rf_cancel_d[IQ_FP_PORT_BASE + 0]  = 1'b0;  // K=4 >= 3: FP0 (r=0..2) never cancels
  assign fp_rf_cancel_d[IQ_FP_PORT_BASE + 1]  = !fp_req_ok_d[4] || !fp_req_ok_d[5];
  assign fp_rf_cancel_d[IQ_FP_PORT_BASE + 2]  = !fp_req_ok_d[6] || !fp_req_ok_d[7];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q         <= '0;
      src1_lsubyp_q   <= '0;
      src2_lsubyp_q   <= '0;
      src3_lsubyp_q   <= '0;
      src1_wbbyp_q    <= '0;
      src2_wbbyp_q    <= '0;
      rf_req_valid_q  <= '0;
      pair_eq_q       <= '0;
      std0_borrow_q   <= 1'b0;
      fp_req_valid_q  <= '0;
      fp_bank_rd_lo_q <= '0;
      fp_bank_rd_hi_q <= '0;
      fp_rf_cancel_q  <= '0;
      for (int r = 0; r < N_FP_RD; r++) fp_rd_sel_q[r] <= '0;
      for (int r = 0; r < N_INT_RD; r++) bank_oh_q[r] <= PRF_BANK_NUM'(1);
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        uop_q[p]       <= '0;
        src1_byp_q[p]  <= '0;
        src2_byp_q[p]  <= '0;
        spec_mask_q[p] <= '0;
      end
    end else begin
      valid_q         <= valid_d;
      rf_req_valid_q  <= rf_req_valid_d;
      bank_oh_q       <= bank_oh_d;
      pair_eq_q       <= pair_eq_d;
      std0_borrow_q   <= std0_borrow_d;
      fp_req_valid_q  <= fp_req_valid_d;
      fp_bank_rd_lo_q <= fp_bank_rd_lo_d;
      fp_bank_rd_hi_q <= fp_bank_rd_hi_d;
      fp_rd_sel_q     <= fp_rd_sel_d;
      fp_rf_cancel_q  <= fp_rf_cancel_d;
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        if (valid_d[p]) begin
          uop_q[p]         <= iss_uop[p];
          src1_byp_q[p]    <= iss_src1_byp[p];
          src2_byp_q[p]    <= iss_src2_byp[p];
          src1_lsubyp_q[p] <= iss_src1_lsubyp[p];
          src2_lsubyp_q[p] <= iss_src2_lsubyp[p];
          src3_lsubyp_q[p] <= iss_src3_lsubyp[p];
          src1_wbbyp_q[p]  <= iss_src1_wbbyp[p];
          src2_wbbyp_q[p]  <= iss_src2_wbbyp[p];
          spec_mask_q[p]   <= iss_spec_mask[p];
        end else if (flush) begin
          spec_mask_q[p]   <= '0;
        end
      end
    end
  end

endmodule

`default_nettype wire
