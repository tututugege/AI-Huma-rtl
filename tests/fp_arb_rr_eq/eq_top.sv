// Cross-cycle side-by-side equivalence test for migrating EXP-121 u_fp_bank_arb + FP WB/FDIV bypass
// exclusion from ISS (iss_rr_reg) to RR (prf):
//   - DUT: production iss_rr_reg + production prf (RR-stage u_fp_bank_arb, pure-FF t=0 launch)
//   - REF: independent golden ISS-stage pre-arb model (exact pre-migration 70c91c1 g_wb_fp_d + ISS
//          u_fp_bank_arb + 239-FF register stage + prf cancel gating)
// Independently verifies every cycle (200k random + directed cycles, sim+--assert & -DSYNTHESIS):
//   1. fp_rf_req_valid[9:0]
//   2. fp_bank_rd_lo[63:0] & fp_bank_rd_hi[79:0]
//   3. fp_rd_sel[0..9]
//   4. prf2iss_rf_cancel[15:11] (including during flush, mispred, and INT+FP STD conflicts!)
//   5. prf2exe_valid[15:11] and FP read data (fsrc1/2/3 on FP0..2 & src2_rdata on STD0..1)
// Covers concurrent flush, branch mispredict (with ROB flag wrap), 9-lane FP/INT WB hits, live FDIV
// bypass (UOP_FDIV vs UOP_FMISC), LSU bypass (src1/2/3_lsubyp), same-uop dup, cross-uop non-dup, and
// 2B x 4R bank conflicts.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
  import isu_pkg::isu_uop_t;
  import exu_ctrl_pkg::xc_inst_t;
  import exu_ctrl_pkg::xc_prf_wb_t;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter int NVEC = 200000
);
  localparam int N_INT_RD   = 2 * ALU_NUM + LSU_AGU_COUNT + LSU_SDU_COUNT;
  localparam int N_AGU_EQ   = (LSU_AGU_COUNT > 1) ? (LSU_AGU_COUNT * (LSU_AGU_COUNT - 1) / 2) : 1;
  localparam int N_FP_RD    = 10;
  localparam int N_FP_DUP   = 7;
  localparam int FP_WB_D_N  = 9;
  localparam int FP_W       = $clog2(FPRF_NUM);
  localparam int FP_RD_TOT  = FPRF_RD_BANK_NUM * FPRF_RD_BANK_PORTS;
  localparam int FP_RD_LO_N = 8;
  localparam int FP_RD_HI_N = ((FPRF_NUM / FPRF_RD_BANK_NUM) + FP_RD_LO_N - 1) / FP_RD_LO_N;
  localparam int FDIV_LANE  = WB_FP_BASE + (ISSUE_WIDTH - IQ_FP_PORT_BASE) - 1;
  localparam int FP_WB_WL [FP_WB_D_N] = '{
    WB_ALU_BASE + 2, WB_ALU_BASE + 3,
    WB_FP_BASE + 0, WB_FP_BASE + 1, WB_FP_BASE + 2,
    WB_LD_BASE + 0, WB_LD_BASE + 1, WB_LD_BASE + 2, WB_LD_BASE + 3
  };

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- Common stimulus inputs (ISS cycle T + EX/RR cycle T) ----
  logic                            rob_flush_q;
  logic                            dec_bcast_mispred;
  logic [ROB_IDX_WIDTH-1:0]        dec_bcast_redirect_rob_idx;
  logic                            dec_bcast_redirect_rob_flag;
  logic [LSU_LDU_COUNT-1:0]        lsu2iss_cancel_valid;
  logic [ISSUE_WIDTH-1:0]          iss_valid;
  isu_uop_t                        iss_uop        [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]              iss_src1_byp   [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]              iss_src2_byp   [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]          iss_src1_lsubyp, iss_src2_lsubyp, iss_src3_lsubyp;
  logic [ISSUE_WIDTH-1:0]          iss_src1_wbbyp, iss_src2_wbbyp;
  logic [LSU_LDU_COUNT-1:0]        iss_spec_mask  [ISSUE_WIDTH];

  logic                            exu_fdiv_byp_next_v;
  logic [PRF_IDX_WIDTH-1:0]        exu_fdiv_byp_next_preg;
  xc_prf_wb_t                      exe2prf        [WB_LANES];
  logic [LSU_LOAD_WB_WIDTH-1:0]    lsu_byp_valid;
  logic [PRF_IDX_WIDTH-1:0]        lsu_byp_dest_preg [LSU_LOAD_WB_WIDTH];
  logic [XLEN_BITS-1:0]            lsu_byp_result    [LSU_LOAD_WB_WIDTH];
  logic [LSU_LOAD_WB_WIDTH-1:0]    lsu_byp_is_w, lsu_byp_is_h;

  logic [XLEN_BITS-1:0]            ftq_pc   [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_PRF_PC_PORT_NUM-1:0]  ftq_pt, ftq_rvc;
  logic [XLEN_BITS-1:0]            ftq_npc  [FTQ_PRF_PC_PORT_NUM];
  logic [COMMIT_WIDTH-1:0]         reclaim_v;
  logic [PRF_IDX_WIDTH-1:0]        reclaim_p [COMMIT_WIDTH];

  // ---- DUT: production iss_rr_reg -> production prf ----
  logic [ISSUE_WIDTH-1:0]                rr_raw_valid, rr_valid;
  isu_uop_t                              rr_uop       [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]                    rr_src1_byp  [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]                    rr_src2_byp  [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]                rr_src1_lsubyp, rr_src2_lsubyp, rr_src3_lsubyp;
  logic [ISSUE_WIDTH-1:0]                rr_src1_wbbyp, rr_src2_wbbyp;
  logic [N_INT_RD-1:0]                   rr_rf_req_valid;
  logic [N_INT_RD-1:0][PRF_BANK_NUM-1:0] rr_bank_oh;
  logic [ALU_NUM-1:0]                    rr_pair_eq;
  logic [N_AGU_EQ-1:0]                   rr_agu_dup_cmp;
  logic                                  rr_std_dup_cmp;
  logic [PRF_BANK_NUM-1:0][N_INT_RD-1:2*ALU_NUM] rr_int_b_uniq;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p1;
  logic [PRF_BANK_NUM-1:0][ALU_NUM-1:0]          rr_int_pr_p2;
  logic [N_FP_RD-1:0]                            rr_fp_rf_req_valid;
  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0]      rr_fp_b_valid;
  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0]      rr_fp_b_uniq;
  logic [N_FP_DUP-1:0]                           rr_fp_dup_cmp;
  logic [FP_WB_D_N-1:0]                          dut_wb_fp_d_valid;
  logic [FP_W-1:0]                               dut_wb_fp_d_preg [FP_WB_D_N];

  for (genvar k = 0; k < FP_WB_D_N; k++) begin : g_dut_wb_fp_d
    localparam int L = FP_WB_WL[k];
    assign dut_wb_fp_d_valid[k] = exe2prf[L].valid && exe2prf[L].dest_en && exe2prf[L].dest_preg[PRF_IDX_WIDTH-1];
    assign dut_wb_fp_d_preg[k]  = exe2prf[L].dest_preg[FP_W-1:0];
  end

  logic [FTQ_IDX_WIDTH-1:0]              dut_ftq_idx [FTQ_PRF_PC_PORT_NUM];
  logic [FTQ_OFFSET_WIDTH-1:0]           dut_ftq_off [FTQ_PRF_PC_PORT_NUM];
  logic [LSU_LOAD_WB_WIDTH-1:0]          dut_awake_v;
  logic [PRF_IDX_WIDTH-1:0]              dut_awake_p [LSU_LOAD_WB_WIDTH];
  logic [ISSUE_WIDTH-1:0]                dut_rf_cancel;
  logic [ISSUE_WIDTH-1:0]                dut_exe_valid;
  xc_inst_t                              dut_exe_uop [ISSUE_WIDTH];
  logic [CSR_IDX_WIDTH-1:0]              dut_csr_idx;

  // TB-local copy of lsubyp_q (under -DSYNTHESIS iss_rr_reg prunes SVA-only src*_lsubyp_q)
  logic [ISSUE_WIDTH-1:0]                tb_src1_lsubyp_q, tb_src2_lsubyp_q, tb_src3_lsubyp_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      tb_src1_lsubyp_q <= '0;
      tb_src2_lsubyp_q <= '0;
      tb_src3_lsubyp_q <= '0;
    end else begin
      for (int p = 0; p < ISSUE_WIDTH; p++) begin
        if (iss_valid[p]) begin
          tb_src1_lsubyp_q[p] <= iss_src1_lsubyp[p];
          tb_src2_lsubyp_q[p] <= iss_src2_lsubyp[p];
          tb_src3_lsubyp_q[p] <= iss_src3_lsubyp[p];
        end
      end
    end
  end

  iss_rr_reg u_dut_rr (
    .clk(clk), .rst_n(rst_n),
    .flush(rob_flush_q), .mispred(dec_bcast_mispred),
    .dec_rob_idx(dec_bcast_redirect_rob_idx), .dec_rob_flag(dec_bcast_redirect_rob_flag),
    .cancel_valid(lsu2iss_cancel_valid),
    .iss_valid(iss_valid), .iss_uop(iss_uop),
    .iss_src1_byp(iss_src1_byp), .iss_src2_byp(iss_src2_byp),
    .iss_src1_lsubyp(iss_src1_lsubyp), .iss_src2_lsubyp(iss_src2_lsubyp),
    .iss_src3_lsubyp(iss_src3_lsubyp),
    .iss_src1_wbbyp(iss_src1_wbbyp), .iss_src2_wbbyp(iss_src2_wbbyp),
    .iss_spec_mask(iss_spec_mask),
    .wb_fp_d_valid(dut_wb_fp_d_valid), .wb_fp_d_preg(dut_wb_fp_d_preg),
    .fdiv_byp_next_v(exu_fdiv_byp_next_v), .fdiv_byp_next_preg(exu_fdiv_byp_next_preg[FP_W-1:0]),
    .rr_raw_valid(rr_raw_valid), .rr_valid(rr_valid), .rr_uop(rr_uop),
    .rr_src1_byp(rr_src1_byp), .rr_src2_byp(rr_src2_byp),
    .rr_src1_lsubyp(rr_src1_lsubyp), .rr_src2_lsubyp(rr_src2_lsubyp),
    .rr_src3_lsubyp(rr_src3_lsubyp),
    .rr_src1_wbbyp(rr_src1_wbbyp), .rr_src2_wbbyp(rr_src2_wbbyp),
    .rr_rf_req_valid(rr_rf_req_valid), .rr_bank_oh(rr_bank_oh),
    .rr_pair_eq(rr_pair_eq),
    .rr_agu_dup_cmp(rr_agu_dup_cmp), .rr_std_dup_cmp(rr_std_dup_cmp),
    .rr_int_b_uniq(rr_int_b_uniq), .rr_int_pr_p1(rr_int_pr_p1), .rr_int_pr_p2(rr_int_pr_p2),
    .rr_fp_rf_req_valid(rr_fp_rf_req_valid),
    .rr_fp_b_valid(rr_fp_b_valid), .rr_fp_b_uniq(rr_fp_b_uniq),
    .rr_fp_dup_cmp(rr_fp_dup_cmp)
  );

  prf u_dut_prf (
    .clk(clk), .rst_n(rst_n),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .rob_bcast_flush(rob_flush_q),
    .iss2prf_raw_valid(rr_raw_valid),
    .iss2prf_valid(rr_valid), .iss2prf_uop(rr_uop),
    .iss2prf_src1_byp(rr_src1_byp), .iss2prf_src2_byp(rr_src2_byp),
    .iss2prf_src1_lsubyp(rr_src1_lsubyp), .iss2prf_src2_lsubyp(rr_src2_lsubyp),
    .iss2prf_src3_lsubyp(rr_src3_lsubyp),
    .iss2prf_src1_wbbyp(rr_src1_wbbyp), .iss2prf_src2_wbbyp(rr_src2_wbbyp),
    .iss2prf_rf_req_valid(rr_rf_req_valid), .iss2prf_bank_oh(rr_bank_oh),
    .iss2prf_pair_eq(rr_pair_eq),
    .iss2prf_agu_dup_cmp(rr_agu_dup_cmp), .iss2prf_std_dup_cmp(rr_std_dup_cmp),
    .iss2prf_int_b_uniq(rr_int_b_uniq), .iss2prf_int_pr_p1(rr_int_pr_p1), .iss2prf_int_pr_p2(rr_int_pr_p2),
    .iss2prf_fp_rf_req_valid(rr_fp_rf_req_valid),
    .iss2prf_fp_b_valid(rr_fp_b_valid), .iss2prf_fp_b_uniq(rr_fp_b_uniq),
    .iss2prf_fp_dup_cmp(rr_fp_dup_cmp),
    .exu2prf_fdiv_byp_next_v(exu_fdiv_byp_next_v),
    .exu2prf_fdiv_byp_next_preg(exu_fdiv_byp_next_preg),
    .exe2prf(exe2prf),
    .lsu_byp_valid(lsu_byp_valid), .lsu_byp_dest_preg(lsu_byp_dest_preg),
    .lsu_byp_result(lsu_byp_result), .lsu_byp_is_w(lsu_byp_is_w), .lsu_byp_is_h(lsu_byp_is_h),
    .lsu_wb_is_w(lsu_byp_is_w), .lsu_wb_is_h(lsu_byp_is_h),
    .ftq_prf_pc_resp_pc(ftq_pc), .ftq_prf_pc_resp_pred_taken(ftq_pt),
    .ftq_prf_pc_resp_is_rvc(ftq_rvc), .ftq_prf_pc_resp_next_pc(ftq_npc),
    .ftq_prf_pc_req_ftq_idx(dut_ftq_idx), .ftq_prf_pc_req_ftq_offset(dut_ftq_off),
    .prf_awake_wake_valid(dut_awake_v), .prf_awake_wake_preg(dut_awake_p),
    .prf2iss_rf_cancel(dut_rf_cancel),
    .prf2exe_valid(dut_exe_valid), .prf2exe_uop(dut_exe_uop), .prf2exe_csr_idx(dut_csr_idx)
  );

  // ---- REF: Independent pre-migration (70c91c1) ISS-stage g_wb_fp_d + u_fp_bank_arb + 239-FF register ----
  logic [FP_WB_D_N-1:0]                  ref_wb_fp_d_valid;
  logic [FP_W-1:0]                       ref_wb_fp_d_preg [FP_WB_D_N];
  logic [ISSUE_WIDTH-1:0]                ref_valid_d;
  logic [N_FP_RD-1:0]                    ref_fp_req_valid_d, ref_fp_req_valid_q;
  logic [FP_W-1:0]                       ref_fp_req_preg_d [N_FP_RD];
  logic [FP_RD_TOT*FP_RD_LO_N-1:0]       ref_bank_rd_lo_d, ref_bank_rd_lo_q;
  logic [FP_RD_TOT*FP_RD_HI_N-1:0]       ref_bank_rd_hi_d, ref_bank_rd_hi_q;
  logic [FP_RD_TOT-1:0]                  ref_rd_sel_d [N_FP_RD];
  logic [FP_RD_TOT-1:0]                  ref_rd_sel_q [N_FP_RD];
  logic [N_FP_RD-1:0]                    ref_req_ok_d;
  logic [ISSUE_WIDTH-1:IQ_STD_PORT_BASE] ref_fp_rf_cancel_d, ref_fp_rf_cancel_q;

  for (genvar k = 0; k < FP_WB_D_N; k++) begin : g_ref_wb_fp_d
    localparam int L = FP_WB_WL[k];
    logic killed;
    assign killed               = dec_bcast_mispred &&
                                  ttg_rob_younger(exe2prf[L].rob_idx, exe2prf[L].rob_flag,
                                                  dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag);
    assign ref_wb_fp_d_valid[k] = !rob_flush_q && exe2prf[L].valid && exe2prf[L].dest_en && !killed &&
                                  (exe2prf[L].dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    assign ref_wb_fp_d_preg[k]  = exe2prf[L].dest_preg[FP_W-1:0];
  end

  always_comb begin
    logic [N_FP_RD-1:0]       raw_en, raw_lsub;
    logic [PRF_IDX_WIDTH-1:0] raw_preg [N_FP_RD];
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      ref_valid_d[p] = !rob_flush_q && iss_valid[p] &&
                       !(dec_bcast_mispred && ttg_rob_younger(iss_uop[p].rob_idx, iss_uop[p].rob_flag,
                                                              dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag));
    end
    raw_en[0]   = ref_valid_d[IQ_FP_PORT_BASE + 0] && iss_uop[IQ_FP_PORT_BASE + 0].src1_en && iss_uop[IQ_FP_PORT_BASE + 0].src1_fp;
    raw_en[1]   = ref_valid_d[IQ_FP_PORT_BASE + 0] && iss_uop[IQ_FP_PORT_BASE + 0].src2_en && iss_uop[IQ_FP_PORT_BASE + 0].src2_fp;
    raw_en[2]   = ref_valid_d[IQ_FP_PORT_BASE + 0] && iss_uop[IQ_FP_PORT_BASE + 0].src3_en;
    raw_en[3]   = ref_valid_d[IQ_FP_PORT_BASE + 1] && iss_uop[IQ_FP_PORT_BASE + 1].src1_en && iss_uop[IQ_FP_PORT_BASE + 1].src1_fp;
    raw_en[4]   = ref_valid_d[IQ_FP_PORT_BASE + 1] && iss_uop[IQ_FP_PORT_BASE + 1].src2_en && iss_uop[IQ_FP_PORT_BASE + 1].src2_fp;
    raw_en[5]   = ref_valid_d[IQ_FP_PORT_BASE + 1] && iss_uop[IQ_FP_PORT_BASE + 1].src3_en;
    raw_en[6]   = ref_valid_d[IQ_FP_PORT_BASE + 2] && iss_uop[IQ_FP_PORT_BASE + 2].src1_en && iss_uop[IQ_FP_PORT_BASE + 2].src1_fp;
    raw_en[7]   = ref_valid_d[IQ_FP_PORT_BASE + 2] && iss_uop[IQ_FP_PORT_BASE + 2].src2_en && iss_uop[IQ_FP_PORT_BASE + 2].src2_fp;
    raw_en[8]   = ref_valid_d[IQ_STD_PORT_BASE + 0] && iss_uop[IQ_STD_PORT_BASE + 0].src2_en && iss_uop[IQ_STD_PORT_BASE + 0].src2_fp;
    raw_en[9]   = ref_valid_d[IQ_STD_PORT_BASE + 1] && iss_uop[IQ_STD_PORT_BASE + 1].src2_en && iss_uop[IQ_STD_PORT_BASE + 1].src2_fp;
    raw_preg[0] = iss_uop[IQ_FP_PORT_BASE + 0].src1_preg;
    raw_preg[1] = iss_uop[IQ_FP_PORT_BASE + 0].src2_preg;
    raw_preg[2] = iss_uop[IQ_FP_PORT_BASE + 0].src3_preg;
    raw_preg[3] = iss_uop[IQ_FP_PORT_BASE + 1].src1_preg;
    raw_preg[4] = iss_uop[IQ_FP_PORT_BASE + 1].src2_preg;
    raw_preg[5] = iss_uop[IQ_FP_PORT_BASE + 1].src3_preg;
    raw_preg[6] = iss_uop[IQ_FP_PORT_BASE + 2].src1_preg;
    raw_preg[7] = iss_uop[IQ_FP_PORT_BASE + 2].src2_preg;
    raw_preg[8] = iss_uop[IQ_STD_PORT_BASE + 0].src2_preg;
    raw_preg[9] = iss_uop[IQ_STD_PORT_BASE + 1].src2_preg;
    raw_lsub[0] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 0];
    raw_lsub[1] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 0];
    raw_lsub[2] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 0];
    raw_lsub[3] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 1];
    raw_lsub[4] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 1];
    raw_lsub[5] = iss_src3_lsubyp[IQ_FP_PORT_BASE + 1];
    raw_lsub[6] = iss_src1_lsubyp[IQ_FP_PORT_BASE + 2];
    raw_lsub[7] = iss_src2_lsubyp[IQ_FP_PORT_BASE + 2];
    raw_lsub[8] = iss_src2_lsubyp[IQ_STD_PORT_BASE + 0];
    raw_lsub[9] = iss_src2_lsubyp[IQ_STD_PORT_BASE + 1];
    for (int r = 0; r < N_FP_RD; r++) begin
      logic wb_hit, fdiv_hit, in_fp;
      in_fp                = (raw_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (raw_preg[r] < PRF_IDX_WIDTH'(TAG_NUM));
      ref_fp_req_preg_d[r] = raw_preg[r][FP_W-1:0];
      wb_hit               = 1'b0;
      for (int k = 0; k < FP_WB_D_N; k++) begin
        if (ref_wb_fp_d_valid[k] && (ref_wb_fp_d_preg[k] == ref_fp_req_preg_d[r])) wb_hit = 1'b1;
      end
      fdiv_hit              = exu_fdiv_byp_next_v && (exu_fdiv_byp_next_preg[FP_W-1:0] == ref_fp_req_preg_d[r]);
      ref_fp_req_valid_d[r] = raw_en[r] && in_fp && !wb_hit && !raw_lsub[r] && !fdiv_hit;
    end
  end

  logic [FPRF_RD_BANK_NUM-1:0][N_FP_RD-1:0] ref_pre_b_req, ref_pre_is_unique;
  logic [6:0]                               ref_pre_dup_cmp;
  always_comb begin
    ref_pre_dup_cmp[0] = ref_fp_req_valid_d[0] && (ref_fp_req_preg_d[0] == ref_fp_req_preg_d[1]);
    ref_pre_dup_cmp[1] = ref_fp_req_valid_d[0] && (ref_fp_req_preg_d[0] == ref_fp_req_preg_d[2]);
    ref_pre_dup_cmp[2] = ref_fp_req_valid_d[1] && (ref_fp_req_preg_d[1] == ref_fp_req_preg_d[2]);
    ref_pre_dup_cmp[3] = ref_fp_req_valid_d[3] && (ref_fp_req_preg_d[3] == ref_fp_req_preg_d[4]);
    ref_pre_dup_cmp[4] = ref_fp_req_valid_d[3] && (ref_fp_req_preg_d[3] == ref_fp_req_preg_d[5]);
    ref_pre_dup_cmp[5] = ref_fp_req_valid_d[4] && (ref_fp_req_preg_d[4] == ref_fp_req_preg_d[5]);
    ref_pre_dup_cmp[6] = ref_fp_req_valid_d[6] && (ref_fp_req_preg_d[6] == ref_fp_req_preg_d[7]);
    for (int b = 0; b < FPRF_RD_BANK_NUM; b++) begin
      for (int r = 0; r < N_FP_RD; r++) begin
        ref_pre_b_req[b][r] = ref_fp_req_valid_d[r] && (ref_fp_req_preg_d[r][0] == b[0]);
      end
      ref_pre_is_unique[b][0] = ref_pre_b_req[b][0];
      ref_pre_is_unique[b][1] = ref_pre_b_req[b][1] && !ref_pre_dup_cmp[0];
      ref_pre_is_unique[b][2] = ref_pre_b_req[b][2] && !(ref_pre_dup_cmp[1] | ref_pre_dup_cmp[2]);
      ref_pre_is_unique[b][3] = ref_pre_b_req[b][3];
      ref_pre_is_unique[b][4] = ref_pre_b_req[b][4] && !ref_pre_dup_cmp[3];
      ref_pre_is_unique[b][5] = ref_pre_b_req[b][5] && !(ref_pre_dup_cmp[4] | ref_pre_dup_cmp[5]);
      ref_pre_is_unique[b][6] = ref_pre_b_req[b][6];
      ref_pre_is_unique[b][7] = ref_pre_b_req[b][7] && !ref_pre_dup_cmp[6];
      ref_pre_is_unique[b][8] = ref_pre_b_req[b][8];
      ref_pre_is_unique[b][9] = ref_pre_b_req[b][9];
    end
  end

  prf_fp_bank_arb #(
    .NREQ(N_FP_RD), .NBANK(FPRF_RD_BANK_NUM), .K(FPRF_RD_BANK_PORTS), .FP_N(FPRF_NUM)
  ) u_ref_arb (
    .req_valid     (ref_fp_req_valid_d),
    .pre_b_req     (ref_pre_b_req),
    .pre_is_unique (ref_pre_is_unique),
    .pre_dup_cmp   (ref_pre_dup_cmp),
    .req_preg      (ref_fp_req_preg_d),
    .bank_rd_lo    (ref_bank_rd_lo_d), .bank_rd_hi(ref_bank_rd_hi_d),
    .rd_sel        (ref_rd_sel_d), .req_ok(ref_req_ok_d)
  );

  assign ref_fp_rf_cancel_d[IQ_STD_PORT_BASE + 0] = !ref_req_ok_d[8];
  assign ref_fp_rf_cancel_d[IQ_STD_PORT_BASE + 1] = !ref_req_ok_d[9];
  assign ref_fp_rf_cancel_d[IQ_FP_PORT_BASE + 0]  = 1'b0;
  assign ref_fp_rf_cancel_d[IQ_FP_PORT_BASE + 1]  = !ref_req_ok_d[4] || !ref_req_ok_d[5];
  assign ref_fp_rf_cancel_d[IQ_FP_PORT_BASE + 2]  = !ref_req_ok_d[6] || !ref_req_ok_d[7];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      ref_fp_req_valid_q <= '0;
      ref_bank_rd_lo_q   <= '0;
      ref_bank_rd_hi_q   <= '0;
      ref_fp_rf_cancel_q <= '0;
      for (int r = 0; r < N_FP_RD; r++) ref_rd_sel_q[r] <= '0;
    end else begin
      ref_fp_req_valid_q <= ref_fp_req_valid_d;
      ref_bank_rd_lo_q   <= ref_bank_rd_lo_d;
      ref_bank_rd_hi_q   <= ref_bank_rd_hi_d;
      ref_rd_sel_q       <= ref_rd_sel_d;
      ref_fp_rf_cancel_q <= ref_fp_rf_cancel_d;
    end
  end

  // ---- Golden flat 160x64 FP RF + WB pipe to verify end-to-end FP operand data ----
  logic [FW-1:0] gold_fp_rf [FPRF_NUM];
  logic          gold_wb_v_q [FP_WB_D_N];
  logic [FP_W-1:0] gold_wb_p_q [FP_WB_D_N];
  logic [FW-1:0] gold_wb_d_q [FP_WB_D_N];

  // PRNG (64-bit xorshift*)
  logic [63:0] rng_s = 64'h243f_6a88_85a3_08d3;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng_s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_s = x;
    return x * 64'h2545_f491_4f6c_dd1d;
  endfunction

  // Scheduled next-cycle FDIV completion state (keeps exu_fdiv_byp_next_v[T] coherent with exe2prf[FDIV_LANE][T+1])
  logic                     pend_fdiv_v = 1'b0;
  logic [PRF_IDX_WIDTH-1:0] pend_fdiv_preg = '0;
  logic [FW-1:0]            pend_fdiv_res = '0;
  logic [ROB_IDX_WIDTH-1:0] pend_fdiv_ridx = '0;
  logic                     pend_fdiv_rflag = 1'b0;

  longint cov_flush = 0, cov_mispred = 0, cov_wb_hit = 0, cov_fdiv_hit = 0, cov_lsubyp = 0;
  longint cov_fp_cancel = 0, cov_std_fp_cancel = 0, cov_wb_killed = 0, cov_fmisc_on_fdiv = 0;
  longint errs = 0;

  task automatic step_cycle(input int cyc);
    logic [63:0] r0, r1, r2;
    bit used_wb_fp_tag [FPRF_NUM];
    bit used_wb_int_tag [PRF_NUM];
    int bank_wr_cnt [FPRF_WR_BANK_NUM];
    int int_lsu_wr_cnt [PRF_BANK_NUM];
    int fpu_wr_cnt;
    logic next_fdiv_v;
    logic [PRF_IDX_WIDTH-1:0] next_fdiv_preg;
    logic [FW-1:0]            next_fdiv_res;
    logic [ROB_IDX_WIDTH-1:0] next_fdiv_ridx;
    logic                     next_fdiv_rflag;
    logic [ISSUE_WIDTH-1:IQ_STD_PORT_BASE] ref_rf_cancel;

    // 1. Global flush / branch mispredict for cycle T
    r0 = next_rng();
    rob_flush_q                 = (r0[4:0] == 5'd0) || (cyc == 10) || (cyc == 11);
    dec_bcast_mispred           = !rob_flush_q && ((r0[7:5] == 3'd0) || (cyc == 12));
    dec_bcast_redirect_rob_idx  = r0[15:8];
    dec_bcast_redirect_rob_flag = r0[16];
    lsu2iss_cancel_valid        = '0;
    if (rob_flush_q) cov_flush++;
    if (dec_bcast_mispred) cov_mispred++;

    // 2. Drive exe2prf[WB_LANES] (respecting architectural invariants: <=2 FPU FP writes, <=2/write-bank, unique tags)
    for (int l = 0; l < WB_LANES; l++) exe2prf[l] = '0;
    lsu_byp_valid = '0;
    lsu_byp_is_w  = '0;
    lsu_byp_is_h  = '0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      lsu_byp_dest_preg[k] = '0;
      lsu_byp_result[k]    = '0;
    end
    for (int p = 0; p < FPRF_NUM; p++) used_wb_fp_tag[p] = 1'b0;
    for (int p = 0; p < PRF_NUM; p++)  used_wb_int_tag[p] = 1'b0;
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) bank_wr_cnt[b] = 0;
    for (int b = 0; b < PRF_BANK_NUM; b++)     int_lsu_wr_cnt[b] = 0;
    fpu_wr_cnt = 0;

    // If previous cycle announced exu_fdiv_byp_next_v (and no flush this cycle), FDIV MUST complete on FDIV_LANE now!
    if (pend_fdiv_v && !rob_flush_q) begin
      int fpid = int'(pend_fdiv_preg) - FP_TAG_BASE;
      int fb   = fpid & (FPRF_WR_BANK_NUM - 1);
      exe2prf[FDIV_LANE].valid     = 1'b1;
      exe2prf[FDIV_LANE].dest_en   = 1'b1;
      exe2prf[FDIV_LANE].dest_preg = pend_fdiv_preg;
      exe2prf[FDIV_LANE].fresult   = pend_fdiv_res;
      exe2prf[FDIV_LANE].result    = pend_fdiv_res;
      exe2prf[FDIV_LANE].op        = dis_pkg::UOP_FDIV;
      exe2prf[FDIV_LANE].rob_idx   = pend_fdiv_ridx;
      exe2prf[FDIV_LANE].rob_flag  = pend_fdiv_rflag;
      used_wb_fp_tag[fpid]         = 1'b1;
      bank_wr_cnt[fb]++;
      fpu_wr_cnt++;
    end

    // Populate other FP-capable WB lanes (ALU2/3 I2F, FP0/1/2, LD0..3) with mix of FP & INT writes
    for (int k = 0; k < FP_WB_D_N; k++) begin
      int L = FP_WB_WL[k];
      bit is_ld  = (L >= WB_LD_BASE) && (L < WB_FP_BASE);
      bit is_fpu = !is_ld;
      if (L == FDIV_LANE && exe2prf[FDIV_LANE].valid) continue;
      r1 = next_rng();
      if (r1[1:0] == 2'd0) begin
        // Mix INT write (<256) on ALU2/3, LD0..3, FP2 vs FP write (>=256), respecting Wave 11
        // 4-bank x 5W INT partition (ALU0/1/BRU0 -> banks 0..1, ALU2/3/BRU1 -> banks 2..3, LD+F2I <= 2/bank).
        if ((r1[3:2] == 2'd0) && (L < WB_FP_BASE || L == FDIV_LANE)) begin
          int ip = 1 + (int'(r1[11:4]) % (PRF_NUM - 1));
          int ib;
          if (L == 0 || L == 1 || L == 4)      ip = (ip & ~2) | 0; // banks 0..1
          else if (L < WB_LD_BASE)             ip = (ip & ~2) | 2; // banks 2..3
          if (ip == 0) ip = (L == 0 || L == 1 || L == 4) ? 1 : 2;
          ib = ip & (PRF_BANK_NUM - 1);
          if (!used_wb_int_tag[ip] &&
              ((L < WB_LD_BASE) || (int_lsu_wr_cnt[ib] < 2))) begin
            logic [63:0] iv = next_rng();
            exe2prf[L].valid     = 1'b1;
            exe2prf[L].dest_en   = 1'b1;
            exe2prf[L].dest_preg = PRF_IDX_WIDTH'(ip);
            exe2prf[L].result    = iv;
            exe2prf[L].fresult   = iv;
            exe2prf[L].rob_idx   = r1[19:12];
            exe2prf[L].rob_flag  = r1[20];
            exe2prf[L].op        = is_ld ? dis_pkg::UOP_LOAD : dis_pkg::UOP_FMISC;
            used_wb_int_tag[ip]  = 1'b1;
            if (L >= WB_LD_BASE) int_lsu_wr_cnt[ib]++;
            if (L == FDIV_LANE) cov_fmisc_on_fdiv++;
          end
        end else if (!is_fpu || (fpu_wr_cnt < FPRF_FPU_WR_PORTS)) begin
          int fpid = int'(r1[11:4]) % FPRF_NUM;
          int fb   = fpid & (FPRF_WR_BANK_NUM - 1);
          if (!used_wb_fp_tag[fpid] && (bank_wr_cnt[fb] < FPRF_WR_BANK_PORTS)) begin
            logic [FW-1:0] val = next_rng();
            logic          bw  = is_ld ? r1[21] : 1'b0;
            logic          bh  = is_ld ? r1[22] : 1'b0;
            exe2prf[L].valid     = 1'b1;
            exe2prf[L].dest_en   = 1'b1;
            exe2prf[L].dest_preg = PRF_IDX_WIDTH'(FP_TAG_BASE + fpid);
            exe2prf[L].result    = val;
            exe2prf[L].fresult   = is_ld ? fp_load_data(val, bw, bh) : val;
            if (is_ld) begin
              lsu_byp_is_w[L - WB_LD_BASE] = bw;
              lsu_byp_is_h[L - WB_LD_BASE] = bh;
            end
            exe2prf[L].rob_idx   = r1[19:12];
            exe2prf[L].rob_flag  = r1[20];
            exe2prf[L].op        = is_ld ? dis_pkg::UOP_LOAD : dis_pkg::UOP_FMISC;
            if (L == FDIV_LANE) cov_fmisc_on_fdiv++;
            used_wb_fp_tag[fpid] = 1'b1;
            bank_wr_cnt[fb]++;
            if (is_fpu) fpu_wr_cnt++;
            if (dec_bcast_mispred &&
                ttg_rob_younger(exe2prf[L].rob_idx, exe2prf[L].rob_flag,
                                dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag))
              cov_wb_killed++;
          end
        end
      end
    end

    // 3. Decide next-cycle FDIV live bypass (announced at cycle T -> completes at cycle T+1!)
    //    Ensure next_fdiv is NOT killed by current rob_flush_q or next cycle's mispred (mirroring exu.sv!)
    r2 = next_rng();
    next_fdiv_v    = !rob_flush_q && ((r2[2:0] == 3'd0) || (cyc == 5));
    next_fdiv_preg = PRF_IDX_WIDTH'(FP_TAG_BASE + (int'(r2[15:8]) % FPRF_NUM));
    next_fdiv_res  = next_rng();
    next_fdiv_ridx = r2[23:16];
    next_fdiv_rflag= r2[24];
    // Note: in exu.sv, if rob_flush_q==1 at cycle T, fdiv_wb_next==0 -> exu_fdiv_byp_next_v==0!
    // Also test defensive !flush gating in iss_rr_reg by occasionally driving exu_fdiv_byp_next_v=1 when rob_flush_q=1
    exu_fdiv_byp_next_v    = next_fdiv_v || (rob_flush_q && r2[25]);
    exu_fdiv_byp_next_preg = next_fdiv_preg;

    // 4. lsu_byp_valid/preg/result cleared above (lsu_byp_is_w/h driven with exe2prf[WB_LD_BASE+k])

    // 5. Drive ISS-stage uops (Ports 11..15) targeting bank conflicts, WB hits, FDIV hits, LSU hits, same-uop dups
    iss_valid       = '0;
    iss_src1_lsubyp = '0;
    iss_src2_lsubyp = '0;
    iss_src3_lsubyp = '0;
    iss_src1_wbbyp  = '0;
    iss_src2_wbbyp  = '0;
    for (int p = 0; p < ISSUE_WIDTH; p++) begin
      iss_uop[p]       = '0;
      iss_src1_byp[p]  = '0;
      iss_src2_byp[p]  = '0;
      iss_spec_mask[p] = '0;
    end

    begin
      logic [63:0] rs = next_rng();
      bit force_same_bank = (rs[1:0] == 2'b00);
      bit fb_sel          = rs[2];
      // Collect active WB FP tags and FDIV tag to deliberately trigger hits!
      int wb_tags [FP_WB_D_N];
      int n_wb_tags = 0;
      for (int k = 0; k < FP_WB_D_N; k++) begin
        int L = FP_WB_WL[k];
        if (exe2prf[L].valid && exe2prf[L].dest_en && (exe2prf[L].dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)))
          wb_tags[n_wb_tags++] = int'(exe2prf[L].dest_preg) - FP_TAG_BASE;
      end

      for (int p = IQ_STD_PORT_BASE; p < ISSUE_WIDTH; p++) begin
        logic [63:0] rp = next_rng();
        // Match isu.sv issue_block = rob_bcast_flush || dec_bcast_mispred contract
        if (!(rob_flush_q || dec_bcast_mispred) && (rp[2:0] != 3'd0)) begin
          iss_valid[p]        = 1'b1;
          iss_uop[p].rob_idx  = rp[10:3];
          iss_uop[p].rob_flag = rp[11];
          if (p < IQ_FP_PORT_BASE) begin
            // STD0 / STD1: src2 may be FP or INT
            iss_uop[p].src2_en = rp[12];
            iss_uop[p].src2_fp = rp[13];
            if (iss_uop[p].src2_fp) begin
              int fpid;
              if (next_fdiv_v && rp[16:14] == 3'd0)
                fpid = int'(next_fdiv_preg) - FP_TAG_BASE;
              else if (n_wb_tags > 0 && rp[16:14] == 3'd1)
                fpid = wb_tags[int'(rp[19:17]) % n_wb_tags];
              else begin
                fpid = int'(rp[27:20]) % FPRF_NUM;
                if (force_same_bank) fpid = (fpid & ~1) | int'(fb_sel);
              end
              iss_uop[p].src2_preg = PRF_IDX_WIDTH'(FP_TAG_BASE + fpid);
              iss_src2_lsubyp[p]   = (rp[30:28] == 3'd0);
            end else begin
              iss_uop[p].src2_preg = PRF_IDX_WIDTH'(1 + (int'(rp[27:20]) % (PRF_NUM - 1)));
              // Keep INT wbbyp accurate for STD0/1 INT src2 (matches isu -> prf SVA contract)
              for (int L = 0; L < WB_LANES; L++) begin
                if ((L < WB_FP_BASE || L == WB_LANES - 1) && !rob_flush_q &&
                    exe2prf[L].valid && exe2prf[L].dest_en &&
                    !(dec_bcast_mispred &&
                      ttg_rob_younger(exe2prf[L].rob_idx, exe2prf[L].rob_flag,
                                      dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag)) &&
                    (exe2prf[L].dest_preg == iss_uop[p].src2_preg)) begin
                  iss_src2_wbbyp[p] = 1'b1;
                end
              end
            end
          end else begin
            // FP0 (13), FP1 (14), FP2 (15: NEVER src3_en!)
            int s1_id, s2_id, s3_id;
            iss_uop[p].src1_en = rp[12];
            iss_uop[p].src1_fp = rp[13];
            iss_uop[p].src2_en = rp[14];
            iss_uop[p].src2_fp = rp[15];
            iss_uop[p].src3_en = (p == IQ_FP_PORT_BASE + 2) ? 1'b0 : rp[16];
            // Pick s1/s2/s3 with rich WB hits, FDIV hits, same-uop dups, and same-bank conflicts
            if (next_fdiv_v && rp[19:17] == 3'd0) s1_id = int'(next_fdiv_preg) - FP_TAG_BASE;
            else if (n_wb_tags > 0 && rp[19:17] == 3'd1) s1_id = wb_tags[int'(rp[22:20]) % n_wb_tags];
            else begin
              s1_id = int'(rp[30:23]) % FPRF_NUM;
              if (force_same_bank) s1_id = (s1_id & ~1) | int'(fb_sel);
            end
            if (rp[33:31] == 3'd0) s2_id = s1_id; // same-uop dup!
            else if (next_fdiv_v && rp[33:31] == 3'd1) s2_id = int'(next_fdiv_preg) - FP_TAG_BASE;
            else if (n_wb_tags > 0 && rp[33:31] == 3'd2) s2_id = wb_tags[int'(rp[36:34]) % n_wb_tags];
            else begin
              s2_id = int'(rp[44:37]) % FPRF_NUM;
              if (force_same_bank) s2_id = (s2_id & ~1) | int'(fb_sel);
            end
            if (rp[47:45] == 3'd0) s3_id = s1_id;
            else if (rp[47:45] == 3'd1) s3_id = s2_id;
            else if (next_fdiv_v && rp[47:45] == 3'd2) s3_id = int'(next_fdiv_preg) - FP_TAG_BASE;
            else if (n_wb_tags > 0 && rp[47:45] == 3'd3) s3_id = wb_tags[int'(rp[50:48]) % n_wb_tags];
            else begin
              s3_id = int'(rp[58:51]) % FPRF_NUM;
              if (force_same_bank) s3_id = (s3_id & ~1) | int'(fb_sel);
            end
            iss_uop[p].src1_preg = iss_uop[p].src1_fp ? PRF_IDX_WIDTH'(FP_TAG_BASE + s1_id) : PRF_IDX_WIDTH'(s1_id);
            iss_uop[p].src2_preg = iss_uop[p].src2_fp ? PRF_IDX_WIDTH'(FP_TAG_BASE + s2_id) : PRF_IDX_WIDTH'(s2_id);
            iss_uop[p].src3_preg = PRF_IDX_WIDTH'(FP_TAG_BASE + s3_id);
            iss_src1_lsubyp[p]   = (rp[60:59] == 2'd0);
            iss_src2_lsubyp[p]   = (rp[62:61] == 2'd0);
            iss_src3_lsubyp[p]   = (p != IQ_FP_PORT_BASE + 2) && (rp[63] && (rp[58:56] == 3'd0));
          end
        end
      end
    end

    #1; // settle combinational RR-stage logic of cycle T (comparing DUT RR vs REF registered ISS!)

    // ---- INDEPENDENT CHECKS AT CYCLE T (RR STAGE) ----
    if (!rob_flush_q) begin
      // 1. Request valid bit-for-bit match
      if (u_dut_prf.fp_rf_req_valid !== ref_fp_req_valid_q) begin
        $display("FAIL cyc=%0d fp_rf_req_valid mismatch: dut=%b ref=%b",
                 cyc, u_dut_prf.fp_rf_req_valid, ref_fp_req_valid_q);
        errs++;
      end
      // 2. 2D one-hot bank read wordlines bit-for-bit match
      if (u_dut_prf.fp_bank_rd_lo !== ref_bank_rd_lo_q) begin
        $display("FAIL cyc=%0d fp_bank_rd_lo mismatch: dut=%h ref=%h",
                 cyc, u_dut_prf.fp_bank_rd_lo, ref_bank_rd_lo_q);
        errs++;
      end
      if (u_dut_prf.fp_bank_rd_hi !== ref_bank_rd_hi_q) begin
        $display("FAIL cyc=%0d fp_bank_rd_hi mismatch: dut=%h ref=%h",
                 cyc, u_dut_prf.fp_bank_rd_hi, ref_bank_rd_hi_q);
        errs++;
      end
      // 3. Per-request rd_sel bit-for-bit match
      for (int r = 0; r < N_FP_RD; r++) begin
        if (u_dut_prf.fp_rd_sel[r] !== ref_rd_sel_q[r]) begin
          $display("FAIL cyc=%0d fp_rd_sel[%0d] mismatch: dut=%b ref=%b",
                   cyc, r, u_dut_prf.fp_rd_sel[r], ref_rd_sel_q[r]);
          errs++;
        end
      end
    end

    // 4. prf2iss_rf_cancel[15:11] EXACT match EVERY cycle (including during rob_flush_q == 1!)
    //    (STD0/1 also OR with INT !rf_req_ok[17..18], which is always 0 here since no INT ALU/AGU reqs!)
    for (int p = IQ_STD_PORT_BASE; p < ISSUE_WIDTH; p++) begin
      ref_rf_cancel[p] = !rob_flush_q && ref_fp_rf_cancel_q[p];
      if (dut_rf_cancel[p] !== ref_rf_cancel[p]) begin
        $display("FAIL cyc=%0d prf2iss_rf_cancel[%0d] mismatch: dut=%b ref=%b flush=%b",
                 cyc, p, dut_rf_cancel[p], ref_rf_cancel[p], rob_flush_q);
        errs++;
      end
      if (dut_exe_valid[p] !== (rr_valid[p] && !ref_rf_cancel[p])) begin
        $display("FAIL cyc=%0d prf2exe_valid[%0d] mismatch: dut=%b ref=%b",
                 cyc, p, dut_exe_valid[p], rr_valid[p] && !ref_rf_cancel[p]);
        errs++;
      end
    end

    // 5. End-to-end FP operand data match vs golden flat 160x64 FP RF + WB + FDIV bypass (when not cancelled & not lsubyp)
    if (!rob_flush_q) begin
      for (int p = IQ_STD_PORT_BASE; p < ISSUE_WIDTH; p++) begin
        if (dut_exe_valid[p]) begin
          if (p >= IQ_FP_PORT_BASE) begin
            for (int s = 0; s < 3; s++) begin
              logic en_s, lsub_s;
              logic [PRF_IDX_WIDTH-1:0] preg_s;
              logic [FW-1:0] dut_val, ref_val;
              if (s == 0) begin
                en_s = rr_uop[p].src1_en && rr_uop[p].src1_fp;
                preg_s = rr_uop[p].src1_preg;
                lsub_s = tb_src1_lsubyp_q[p];
                dut_val = dut_exe_uop[p].fsrc1;
              end else if (s == 1) begin
                en_s = rr_uop[p].src2_en && rr_uop[p].src2_fp;
                preg_s = rr_uop[p].src2_preg;
                lsub_s = tb_src2_lsubyp_q[p];
                dut_val = dut_exe_uop[p].fsrc2;
              end else begin
                en_s = (p != IQ_FP_PORT_BASE + 2) && rr_uop[p].src3_en;
                preg_s = rr_uop[p].src3_preg;
                lsub_s = tb_src3_lsubyp_q[p];
                dut_val = dut_exe_uop[p].fsrc3;
              end
              if (en_s && !lsub_s && (preg_s >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (preg_s < PRF_IDX_WIDTH'(TAG_NUM))) begin
                int pid = int'(preg_s) - FP_TAG_BASE;
                bit hit_fu = exe2prf[FDIV_LANE].valid && exe2prf[FDIV_LANE].dest_en &&
                             (exe2prf[FDIV_LANE].dest_preg == preg_s);
                bit hit_wb = 1'b0;
                logic [FW-1:0] wb_v = '0;
                for (int k = 0; k < FP_WB_D_N; k++) begin
                  if (gold_wb_v_q[k] && (gold_wb_p_q[k] == FP_W'(pid))) begin
                    hit_wb = 1'b1;
                    wb_v   = gold_wb_d_q[k];
                  end
                end
                ref_val = hit_fu ? exe2prf[FDIV_LANE].fresult : (hit_wb ? wb_v : gold_fp_rf[pid]);
                if (dut_val !== ref_val) begin
                  $display("FAIL cyc=%0d FP data mismatch p=%0d s=%0d preg=%0d dut=%h ref=%h (fu=%0b wb=%0b)",
                           cyc, p, s, preg_s, dut_val, ref_val, hit_fu, hit_wb);
                  errs++;
                end
                if (hit_fu) cov_fdiv_hit++;
                if (hit_wb) cov_wb_hit++;
              end
              if (en_s && lsub_s) cov_lsubyp++;
            end
          end else if (rr_uop[p].src2_en && rr_uop[p].src2_fp && !tb_src2_lsubyp_q[p] &&
                       (rr_uop[p].src2_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                       (rr_uop[p].src2_preg < PRF_IDX_WIDTH'(TAG_NUM))) begin
            int pid = int'(rr_uop[p].src2_preg) - FP_TAG_BASE;
            bit hit_fu = exe2prf[FDIV_LANE].valid && exe2prf[FDIV_LANE].dest_en &&
                         (exe2prf[FDIV_LANE].dest_preg == rr_uop[p].src2_preg);
            bit hit_wb = 1'b0;
            logic [FW-1:0] wb_v = '0;
            logic [FW-1:0] ref_val;
            for (int k = 0; k < FP_WB_D_N; k++) begin
              if (gold_wb_v_q[k] && (gold_wb_p_q[k] == FP_W'(pid))) begin
                hit_wb = 1'b1;
                wb_v   = gold_wb_d_q[k];
              end
            end
            ref_val = hit_fu ? exe2prf[FDIV_LANE].fresult : (hit_wb ? wb_v : gold_fp_rf[pid]);
            if (dut_exe_uop[p].src2_rdata !== ref_val) begin
              $display("FAIL cyc=%0d STD FP data mismatch p=%0d preg=%0d dut=%h ref=%h",
                       cyc, p, rr_uop[p].src2_preg, dut_exe_uop[p].src2_rdata, ref_val);
              errs++;
            end
          end
        end
      end
      if (ref_rf_cancel[IQ_FP_PORT_BASE + 1] || ref_rf_cancel[IQ_FP_PORT_BASE + 2]) cov_fp_cancel++;
      if (ref_rf_cancel[IQ_STD_PORT_BASE + 0] || ref_rf_cancel[IQ_STD_PORT_BASE + 1]) cov_std_fp_cancel++;
    end

    if (errs >= 10) begin
      $display("ABORTING after %0d errors at cyc=%0d", errs, cyc);
      $fatal(1);
    end

    // ---- Clock edge: advance DUT, REF, and golden FP RF + WB pipe ----
    @(posedge clk);
    // Commit current WB pipe writes into golden FP RF
    for (int k = 0; k < FP_WB_D_N; k++) begin
      if (gold_wb_v_q[k]) gold_fp_rf[gold_wb_p_q[k]] = gold_wb_d_q[k];
    end
    // Latch next WB pipe writes (exact match to prf_wb_pipe!)
    for (int k = 0; k < FP_WB_D_N; k++) begin
      int L = FP_WB_WL[k];
      logic killed = dec_bcast_mispred &&
                     ttg_rob_younger(exe2prf[L].rob_idx, exe2prf[L].rob_flag,
                                     dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag);
      gold_wb_v_q[k] = !rob_flush_q && exe2prf[L].valid && exe2prf[L].dest_en && !killed &&
                       (exe2prf[L].dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                       (exe2prf[L].dest_preg < PRF_IDX_WIDTH'(TAG_NUM));
      gold_wb_p_q[k] = exe2prf[L].dest_preg[FP_W-1:0];
      gold_wb_d_q[k] = exe2prf[L].fresult;
    end
    pend_fdiv_v     = next_fdiv_v;
    pend_fdiv_preg  = next_fdiv_preg;
    pend_fdiv_res   = next_fdiv_res;
    pend_fdiv_ridx  = next_fdiv_ridx;
    pend_fdiv_rflag = next_fdiv_rflag;
    #1;
  endtask

  initial begin
    rob_flush_q = 1'b0;
    dec_bcast_mispred = 1'b0;
    dec_bcast_redirect_rob_idx = '0;
    dec_bcast_redirect_rob_flag = 1'b0;
    lsu2iss_cancel_valid = '0;
    iss_valid = '0;
    iss_src1_lsubyp = '0; iss_src2_lsubyp = '0; iss_src3_lsubyp = '0;
    iss_src1_wbbyp = '0; iss_src2_wbbyp = '0;
    exu_fdiv_byp_next_v = 1'b0; exu_fdiv_byp_next_preg = '0;
    lsu_byp_valid = '0; lsu_byp_is_w = '0; lsu_byp_is_h = '0;
    ftq_pt = '0; ftq_rvc = '0; reclaim_v = '0;
    for (int i = 0; i < ISSUE_WIDTH; i++) begin
      iss_uop[i] = '0; iss_src1_byp[i] = '0; iss_src2_byp[i] = '0; iss_spec_mask[i] = '0;
    end
    for (int l = 0; l < WB_LANES; l++) exe2prf[l] = '0;
    for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
      lsu_byp_dest_preg[k] = '0; lsu_byp_result[k] = '0;
    end
    for (int k = 0; k < FTQ_PRF_PC_PORT_NUM; k++) begin
      ftq_pc[k] = '0; ftq_npc[k] = '0;
    end
    for (int k = 0; k < COMMIT_WIDTH; k++) reclaim_p[k] = '0;
    for (int p = 0; p < FPRF_NUM; p++) gold_fp_rf[p] = '0;
    for (int k = 0; k < FP_WB_D_N; k++) begin
      gold_wb_v_q[k] = 1'b0; gold_wb_p_q[k] = '0; gold_wb_d_q[k] = '0;
    end

    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int c = 0; c < NVEC; c++) step_cycle(c);

    if (errs != 0) begin
      $display("FAIL fp_arb_rr_eq: %0d errors in %0d cycles", errs, NVEC);
      $fatal(1);
    end
    if (cov_flush == 0 || cov_mispred == 0 || cov_wb_hit == 0 || cov_fdiv_hit == 0 ||
        cov_lsubyp == 0 || cov_fp_cancel == 0 || cov_std_fp_cancel == 0 ||
        cov_wb_killed == 0 || cov_fmisc_on_fdiv == 0) begin
      $display("FAIL fp_arb_rr_eq: incomplete coverage: flush=%0d mispred=%0d wb=%0d fdiv=%0d lsu=%0d fpcn=%0d stdcn=%0d wbk=%0d fmisc=%0d",
               cov_flush, cov_mispred, cov_wb_hit, cov_fdiv_hit, cov_lsubyp,
               cov_fp_cancel, cov_std_fp_cancel, cov_wb_killed, cov_fmisc_on_fdiv);
      $fatal(1);
    end
    $display("PASS fp_arb_rr_eq: %0d cyc, 0 errors (flush=%0d mispred=%0d wb_hit=%0d fdiv_hit=%0d lsubyp=%0d fp_cn=%0d std_cn=%0d wb_kill=%0d fmisc=%0d)",
             NVEC, cov_flush, cov_mispred, cov_wb_hit, cov_fdiv_hit, cov_lsubyp,
             cov_fp_cancel, cov_std_fp_cancel, cov_wb_killed, cov_fmisc_on_fdiv);
    $finish;
  end
endmodule

`default_nettype wire
