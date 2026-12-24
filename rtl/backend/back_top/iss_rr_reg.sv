// Ref: back-end/Exu/Exu.cpp  Exu::seq / Exu::ready (ISS -> RR pipeline register, Wall #2)
`default_nettype none

module iss_rr_reg
  import ttg_cfg_pkg::*;
  import isu_pkg::isu_uop_t;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter int N_INT_RD = 2 * ALU_NUM + LSU_AGU_COUNT + LSU_SDU_COUNT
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
  input  logic [ISSUE_WIDTH-1:0]      iss_src1_wbbyp,
  input  logic [ISSUE_WIDTH-1:0]      iss_src2_wbbyp,
  input  logic [LSU_LDU_COUNT-1:0]    iss_spec_mask   [ISSUE_WIDTH],
  output logic [ISSUE_WIDTH-1:0]      rr_raw_valid,
  output logic [ISSUE_WIDTH-1:0]      rr_valid,
  output isu_uop_t                    rr_uop          [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]          rr_src1_byp     [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]          rr_src2_byp     [ISSUE_WIDTH],
  output logic [ISSUE_WIDTH-1:0]      rr_src1_lsubyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src2_lsubyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src1_wbbyp,
  output logic [ISSUE_WIDTH-1:0]      rr_src2_wbbyp,
  output logic [N_INT_RD-1:0]         rr_rf_req_valid,
  output logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0] rr_bank_oh,
  output logic [ALU_NUM-1:0]          rr_pair_eq,
  output logic                        rr_std0_borrow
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
  logic [ISSUE_WIDTH-1:0]             src1_lsubyp_q, src2_lsubyp_q;
  logic [ISSUE_WIDTH-1:0]             src1_wbbyp_q, src2_wbbyp_q;
  logic [LSU_LDU_COUNT-1:0]           spec_mask_q [ISSUE_WIDTH];

  // W7-C: pre-registered INT PRF bank-arb qualifiers (pure FFs at t=0 for u_prf/u_bank_arb)
  logic [N_INT_RD-1:0]                      rf_req_valid_q, rf_req_valid_d;
  logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0]    bank_oh_q, bank_oh_d;
  logic [ALU_NUM-1:0]                       pair_eq_q, pair_eq_d;
  logic                                     std0_borrow_q, std0_borrow_d;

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
      rr_src1_wbbyp[p]  = src1_wbbyp_q[p];
      rr_src2_wbbyp[p]  = src2_wbbyp_q[p];
    end

    rr_rf_req_valid = rf_req_valid_q;
    rr_bank_oh      = bank_oh_q;
    rr_pair_eq      = pair_eq_q;
    rr_std0_borrow  = std0_borrow_q;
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

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q        <= '0;
      src1_lsubyp_q  <= '0;
      src2_lsubyp_q  <= '0;
      src1_wbbyp_q   <= '0;
      src2_wbbyp_q   <= '0;
      rf_req_valid_q <= '0;
      pair_eq_q      <= '0;
      std0_borrow_q  <= 1'b0;
      for (int r = 0; r < N_INT_RD; r++) bank_oh_q[r] <= PRF_BANK_NUM'(1);
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        uop_q[p]       <= '0;
        src1_byp_q[p]  <= '0;
        src2_byp_q[p]  <= '0;
        spec_mask_q[p] <= '0;
      end
    end else begin
      valid_q        <= valid_d;
      rf_req_valid_q <= rf_req_valid_d;
      bank_oh_q      <= bank_oh_d;
      pair_eq_q      <= pair_eq_d;
      std0_borrow_q  <= std0_borrow_d;
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        if (valid_d[p]) begin
          uop_q[p]         <= iss_uop[p];
          src1_byp_q[p]    <= iss_src1_byp[p];
          src2_byp_q[p]    <= iss_src2_byp[p];
          src1_lsubyp_q[p] <= iss_src1_lsubyp[p];
          src2_lsubyp_q[p] <= iss_src2_lsubyp[p];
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
