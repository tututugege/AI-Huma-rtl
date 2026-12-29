// Ref: back-end/Exu/Exu.cpp  class Exu  (exu_ctrl + the functional units)
// Exu composite: exu_ctrl (Exu::comb_* without the functional units) + the 27 functional units (the CSR FU needs no
// hardware, see below); docs/modules/back_top.md has the contract with each FU.
`default_nettype none

module exu
  import ttg_cfg_pkg::*;
  import exu_fu_pkg::*;
  import exu_ctrl_pkg::*;
  import fp_pkg::*;
  import ttg_util_pkg::ttg_rob_younger;
(
  input  logic clk,
  input  logic rst_n,
  input  logic rob_bcast_flush,
  input  logic dec_bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0] dec_bcast_redirect_rob_idx,
  input  logic dec_bcast_redirect_rob_flag,
  input  logic [XLEN_BITS-1:0] csr2exe_rdata,
  input  logic [2:0] csr2exe_frm,
  input  logic [ISSUE_WIDTH-1:0] prf2exe_valid,
  input  xc_inst_t prf2exe_uop [ISSUE_WIDTH],
  input  logic [CSR_IDX_WIDTH-1:0] prf2exe_csr_idx,
  input  logic [XLEN_BITS-1:0] lsu2exe_wb_uop_diag_val [LSU_LOAD_WB_WIDTH],
  input  logic [XLEN_BITS-1:0] lsu2exe_wb_uop_result [LSU_LOAD_WB_WIDTH],
  input  logic [PRF_IDX_WIDTH-1:0] lsu2exe_wb_uop_dest_preg [LSU_LOAD_WB_WIDTH],
  input  logic [ROB_IDX_WIDTH-1:0] lsu2exe_wb_uop_rob_idx [LSU_LOAD_WB_WIDTH],
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_rob_flag,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_dest_en,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_page_fault_load,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_is_w,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_is_h,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_page_fault_store,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_misalign_load,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_uop_misalign_store,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] lsu2exe_wb_valid,
  input  logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_valid,
  input  logic [XLEN_BITS-1:0] lsu2exe_sta_wb_uop_diag_val [LSU_STA_COUNT],
  input  logic [XLEN_BITS-1:0] lsu2exe_sta_wb_uop_result [LSU_STA_COUNT],
  input  logic [ROB_IDX_WIDTH-1:0] lsu2exe_sta_wb_uop_rob_idx [LSU_STA_COUNT],
  input  logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_rob_flag,
  input  logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_page_fault_store,
  input  logic [LSU_STA_COUNT-1:0] lsu2exe_sta_wb_uop_misalign_store,
  input  xc_vio_req_t lsu2exe_vio_req [LSU_STA_COUNT],
  output logic exe2csr_we,
  output logic [11:0] exe2csr_idx,
  output logic [XLEN_BITS-1:0] exe2csr_wdata,
  output logic [1:0] exe2csr_wcmd,
  output logic exe2iss_div_wb_in2,
  output logic exe2iss_div_wake_valid,
  output logic [PRF_IDX_WIDTH-1:0] exe2iss_div_wake_preg,
  output xc_prf_wb_t exe2prf [WB_LANES],
  output xc_rob_wb_t exu2rob [ROB_WB_WIDTH],
  output xc_vio_req_t exu2rob_vio [LSU_STA_COUNT],
  output xc_agu_req_t exe2lsu_agu [LSU_AGU_COUNT],
  output logic [LSU_SDU_COUNT-1:0] exe2lsu_sdu_req_valid,
  output logic [XLEN_BITS-1:0] exe2lsu_sdu_req_uop_result [LSU_SDU_COUNT],
  output logic [ROB_IDX_WIDTH-1:0] exe2lsu_sdu_req_uop_rob_idx [LSU_SDU_COUNT],
  output logic [LSU_SDU_COUNT-1:0] exe2lsu_sdu_req_uop_rob_flag,
  output logic [5:0] exe2lsu_sdu_req_uop_stq_idx [LSU_SDU_COUNT],
  output logic exu2id_mispred,
  output logic [XLEN_BITS-1:0] exu2id_redirect_pc,
  output logic [ROB_IDX_WIDTH-1:0] exu2id_redirect_rob_idx,
  output logic exu2id_redirect_rob_flag,
  output logic [5:0] exu2id_ftq_idx,
  output logic [FTQ_OFFSET_WIDTH-1:0] exu2id_ftq_offset,
  output logic [XLEN_BITS-1:0] exu2id_br_pc,
  output logic exu2id_br_is_rvc,
  output logic exu2id_br_taken,
  // EXP-121 + v4a_2p2_lsu2: pure-FF FPU/F2I bank WB due counts (to LSU) & next-cycle FDIV bypass (to iss_rr_reg)
  output logic [1:0]               exu_fpu_due_now_bank  [FPRF_WR_BANK_NUM],
  output logic [1:0]               exu_fpu_due_next_bank [FPRF_WR_BANK_NUM],
  output logic [PRF_BANK_NUM-1:0]  exu_f2i_due_now_bank,
  output logic [PRF_BANK_NUM-1:0]  exu_f2i_due_next_bank,
  output logic                     exu_fdiv_byp_next_v,
  output logic [PRF_IDX_WIDTH-1:0] exu_fdiv_byp_next_preg
);

  // ---- functional-unit side of exu_ctrl
  logic [XLEN_BITS-1:0] fu_alu_result [ALU_NUM];
  logic [XLEN_BITS-1:0] fu_agu_result [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0] fu_sdu_result [LSU_SDU_COUNT];
  logic [XLEN_BITS-1:0] fu_bru_diag_val [BRU_NUM];
  logic [XLEN_BITS-1:0] fu_bru_result [BRU_NUM];
  logic fu_bru_mispred [BRU_NUM];
  logic fu_bru_br_taken [BRU_NUM];
  logic div_wb_in2 [DIV_NUM];
  logic [N_MC-1:0] fu_mc_complete;
  logic [XLEN_BITS-1:0] fu_mc_result [N_MC];
  logic [PRF_IDX_WIDTH-1:0] fu_mc_dest_preg [N_MC];
  logic [N_MC-1:0] fu_mc_dest_en;
  logic [ROB_IDX_WIDTH-1:0] fu_mc_rob_idx [N_MC];
  logic [N_MC-1:0] fu_mc_rob_flag;
  logic [N_FPU-1:0] fu_fp_complete;
  logic [XLEN_BITS-1:0] fu_fp_result [N_FPU];
  logic [FW-1:0] fu_fp_fresult [N_FPU];
  logic [FFLAGS_W-1:0] fu_fp_fflags [N_FPU];
  logic [N_FPU-1:0] fu_fp_illegal;
  logic [PRF_IDX_WIDTH-1:0] fu_fp_dest_preg [N_FPU];
  logic [N_FPU-1:0] fu_fp_dest_en;
  logic [ROB_IDX_WIDTH-1:0] fu_fp_rob_idx [N_FPU];
  logic [N_FPU-1:0] fu_fp_rob_flag;

  logic exu2fu_flush_all;
  logic exu2fu_flush_br;
  logic [ROB_IDX_WIDTH-1:0] exu2fu_flush_rob_idx;
  logic exu2fu_flush_rob_flag;
  alu_ctl_t exu2fu_alu_ctl [ALU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_alu_opa [ALU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_alu_opb [ALU_NUM];
  logic [dis_pkg::UOP_TYPE_W-1:0] exu2fu_bru_op [BRU_NUM];
  logic [2:0] exu2fu_bru_func3 [BRU_NUM];
  logic exu2fu_bru_src1_en [BRU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_bru_src1_rdata [BRU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_bru_src2_rdata [BRU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_bru_pc [BRU_NUM];
  logic [31:0] exu2fu_bru_imm [BRU_NUM];
  logic exu2fu_bru_ftq_pred_taken [BRU_NUM];
  logic exu2fu_bru_ftq_is_rvc [BRU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_bru_ftq_next_pc [BRU_NUM];
  logic [XLEN_BITS-1:0] exu2fu_agu_src1_rdata [LSU_AGU_COUNT];
  logic [31:0] exu2fu_agu_imm [LSU_AGU_COUNT];
  logic [XLEN_BITS-1:0] exu2fu_sdu_src2_rdata [LSU_SDU_COUNT];
  logic [N_MC-1:0] exu2fu_mc_en;
  logic [2:0] exu2fu_mc_func3 [N_MC];
  logic exu2fu_mc_is_word [N_MC];
  /* verilator lint_off UNUSEDSIGNAL */
  logic exu2fu_mc_is_clmul [N_MC];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [XLEN_BITS-1:0] exu2fu_mc_src1_rdata [N_MC];
  logic [XLEN_BITS-1:0] exu2fu_mc_src2_rdata [N_MC];
  logic [PRF_IDX_WIDTH-1:0] exu2fu_mc_dest_preg [N_MC];
  logic [N_MC-1:0] exu2fu_mc_dest_en;
  logic [ROB_IDX_WIDTH-1:0] exu2fu_mc_rob_idx [N_MC];
  logic [N_MC-1:0] exu2fu_mc_rob_flag;
  logic [N_FPU-1:0] exu2fu_fp_en;
  logic [2:0] exu2fu_fp_func3 [N_FPU];
  logic [6:0] exu2fu_fp_func7 [N_FPU];
  logic [31:0] exu2fu_fp_imm [N_FPU];
  logic [XLEN_BITS-1:0] exu2fu_fp_src1_rdata [N_FPU];
  logic [FW-1:0] exu2fu_fp_fsrc1 [N_FPU];
  logic [FW-1:0] exu2fu_fp_fsrc2 [N_FPU];
  logic [FW-1:0] exu2fu_fp_fsrc3 [N_FPU];
  logic [PRF_IDX_WIDTH-1:0] exu2fu_fp_dest_preg [N_FPU];
  logic [N_FPU-1:0] exu2fu_fp_dest_en;
  logic [ROB_IDX_WIDTH-1:0] exu2fu_fp_rob_idx [N_FPU];
  logic [N_FPU-1:0] exu2fu_fp_rob_flag;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only LAT=2 FP units (FMISC/I2F) consume exu2fu_fp_occ_*
  logic [N_FPU-1:0] exu2fu_fp_occ_fp;
  logic [N_FPU-1:0] exu2fu_fp_occ_int;
  logic [1:0]       exu2fu_fp_occ_bank [N_FPU];
  /* verilator lint_on UNUSEDSIGNAL */

  // ---- exu_ctrl: slots, port arbitration, write-back / bypass / ROB / LSU / CSR / branch outputs
  exu_ctrl u_ctrl (
    .clk(clk), .rst_n(rst_n),
    .rob_bcast_flush(rob_bcast_flush),
    .dec_bcast_mispred(dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx(dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .csr2exe_rdata(csr2exe_rdata),
    .prf2exe_valid(prf2exe_valid),
    .prf2exe_uop(prf2exe_uop),
    .prf2exe_csr_idx(prf2exe_csr_idx),
    .lsu2exe_wb_uop_diag_val(lsu2exe_wb_uop_diag_val),
    .lsu2exe_wb_uop_result(lsu2exe_wb_uop_result),
    .lsu2exe_wb_uop_dest_preg(lsu2exe_wb_uop_dest_preg),
    .lsu2exe_wb_uop_rob_idx(lsu2exe_wb_uop_rob_idx),
    .lsu2exe_wb_uop_rob_flag(lsu2exe_wb_uop_rob_flag),
    .lsu2exe_wb_uop_dest_en(lsu2exe_wb_uop_dest_en),
    .lsu2exe_wb_uop_page_fault_load(lsu2exe_wb_uop_page_fault_load),
    .lsu2exe_wb_uop_is_w(lsu2exe_wb_uop_is_w),
    .lsu2exe_wb_uop_is_h(lsu2exe_wb_uop_is_h),
    .lsu2exe_wb_uop_page_fault_store(lsu2exe_wb_uop_page_fault_store),
    .lsu2exe_wb_uop_misalign_load(lsu2exe_wb_uop_misalign_load),
    .lsu2exe_wb_uop_misalign_store(lsu2exe_wb_uop_misalign_store),
    .lsu2exe_wb_valid(lsu2exe_wb_valid),
    .lsu2exe_sta_wb_valid(lsu2exe_sta_wb_valid),
    .lsu2exe_sta_wb_uop_diag_val(lsu2exe_sta_wb_uop_diag_val),
    .lsu2exe_sta_wb_uop_result(lsu2exe_sta_wb_uop_result),
    .lsu2exe_sta_wb_uop_rob_idx(lsu2exe_sta_wb_uop_rob_idx),
    .lsu2exe_sta_wb_uop_rob_flag(lsu2exe_sta_wb_uop_rob_flag),
    .lsu2exe_sta_wb_uop_page_fault_store(lsu2exe_sta_wb_uop_page_fault_store),
    .lsu2exe_sta_wb_uop_misalign_store(lsu2exe_sta_wb_uop_misalign_store),
    .lsu2exe_vio_req(lsu2exe_vio_req),
    .exe2csr_we(exe2csr_we),
    .exe2csr_idx(exe2csr_idx),
    .exe2csr_wdata(exe2csr_wdata),
    .exe2csr_wcmd(exe2csr_wcmd),
    .exe2prf(exe2prf),
    .exu2rob(exu2rob),
    .exu2rob_vio(exu2rob_vio),
    .exe2lsu_agu(exe2lsu_agu),
    .exe2lsu_sdu_req_valid(exe2lsu_sdu_req_valid),
    .exe2lsu_sdu_req_uop_result(exe2lsu_sdu_req_uop_result),
    .exe2lsu_sdu_req_uop_rob_idx(exe2lsu_sdu_req_uop_rob_idx),
    .exe2lsu_sdu_req_uop_rob_flag(exe2lsu_sdu_req_uop_rob_flag),
    .exe2lsu_sdu_req_uop_stq_idx(exe2lsu_sdu_req_uop_stq_idx),
    .exu2id_mispred(exu2id_mispred),
    .exu2id_redirect_pc(exu2id_redirect_pc),
    .exu2id_redirect_rob_idx(exu2id_redirect_rob_idx),
    .exu2id_redirect_rob_flag(exu2id_redirect_rob_flag),
    .exu2id_ftq_idx(exu2id_ftq_idx),
    .exu2id_ftq_offset(exu2id_ftq_offset),
    .exu2id_br_pc(exu2id_br_pc),
    .exu2id_br_is_rvc(exu2id_br_is_rvc),
    .exu2id_br_taken(exu2id_br_taken),
    .fu_alu_result(fu_alu_result),
    .fu_agu_result(fu_agu_result),
    .fu_sdu_result(fu_sdu_result),
    .fu_bru_diag_val(fu_bru_diag_val),
    .fu_bru_result(fu_bru_result),
    .fu_bru_mispred(fu_bru_mispred),
    .fu_bru_br_taken(fu_bru_br_taken),
    .fu_mc_complete(fu_mc_complete),
    .fu_mc_result(fu_mc_result),
    .fu_mc_dest_preg(fu_mc_dest_preg),
    .fu_mc_dest_en(fu_mc_dest_en),
    .fu_mc_rob_idx(fu_mc_rob_idx),
    .fu_mc_rob_flag(fu_mc_rob_flag),
    .fu_fp_complete(fu_fp_complete),
    .fu_fp_result(fu_fp_result),
    .fu_fp_fresult(fu_fp_fresult),
    .fu_fp_fflags(fu_fp_fflags),
    .fu_fp_illegal(fu_fp_illegal),
    .fu_fp_dest_preg(fu_fp_dest_preg),
    .fu_fp_dest_en(fu_fp_dest_en),
    .fu_fp_rob_idx(fu_fp_rob_idx),
    .fu_fp_rob_flag(fu_fp_rob_flag),
    .exu2fu_flush_all(exu2fu_flush_all),
    .exu2fu_flush_br(exu2fu_flush_br),
    .exu2fu_flush_rob_idx(exu2fu_flush_rob_idx),
    .exu2fu_flush_rob_flag(exu2fu_flush_rob_flag),
    .exu2fu_alu_ctl(exu2fu_alu_ctl),
    .exu2fu_alu_opa(exu2fu_alu_opa),
    .exu2fu_alu_opb(exu2fu_alu_opb),
    .exu2fu_bru_op(exu2fu_bru_op),
    .exu2fu_bru_func3(exu2fu_bru_func3),
    .exu2fu_bru_src1_en(exu2fu_bru_src1_en),
    .exu2fu_bru_src1_rdata(exu2fu_bru_src1_rdata),
    .exu2fu_bru_src2_rdata(exu2fu_bru_src2_rdata),
    .exu2fu_bru_pc(exu2fu_bru_pc),
    .exu2fu_bru_imm(exu2fu_bru_imm),
    .exu2fu_bru_ftq_pred_taken(exu2fu_bru_ftq_pred_taken),
    .exu2fu_bru_ftq_is_rvc(exu2fu_bru_ftq_is_rvc),
    .exu2fu_bru_ftq_next_pc(exu2fu_bru_ftq_next_pc),
    .exu2fu_agu_src1_rdata(exu2fu_agu_src1_rdata),
    .exu2fu_agu_imm(exu2fu_agu_imm),
    .exu2fu_sdu_src2_rdata(exu2fu_sdu_src2_rdata),
    .exu2fu_mc_en(exu2fu_mc_en),
    .exu2fu_mc_func3(exu2fu_mc_func3),
    .exu2fu_mc_is_word(exu2fu_mc_is_word),
    .exu2fu_mc_is_clmul(exu2fu_mc_is_clmul),
    .exu2fu_mc_src1_rdata(exu2fu_mc_src1_rdata),
    .exu2fu_mc_src2_rdata(exu2fu_mc_src2_rdata),
    .exu2fu_mc_dest_preg(exu2fu_mc_dest_preg),
    .exu2fu_mc_dest_en(exu2fu_mc_dest_en),
    .exu2fu_mc_rob_idx(exu2fu_mc_rob_idx),
    .exu2fu_mc_rob_flag(exu2fu_mc_rob_flag),
    .exu2fu_fp_en(exu2fu_fp_en),
    .exu2fu_fp_func3(exu2fu_fp_func3),
    .exu2fu_fp_func7(exu2fu_fp_func7),
    .exu2fu_fp_imm(exu2fu_fp_imm),
    .exu2fu_fp_src1_rdata(exu2fu_fp_src1_rdata),
    .exu2fu_fp_fsrc1(exu2fu_fp_fsrc1),
    .exu2fu_fp_fsrc2(exu2fu_fp_fsrc2),
    .exu2fu_fp_fsrc3(exu2fu_fp_fsrc3),
    .exu2fu_fp_dest_preg(exu2fu_fp_dest_preg),
    .exu2fu_fp_dest_en(exu2fu_fp_dest_en),
    .exu2fu_fp_rob_idx(exu2fu_fp_rob_idx),
    .exu2fu_fp_rob_flag(exu2fu_fp_rob_flag),
    .exu2fu_fp_occ_fp(exu2fu_fp_occ_fp),
    .exu2fu_fp_occ_int(exu2fu_fp_occ_int),
    .exu2fu_fp_occ_bank(exu2fu_fp_occ_bank)
  );

  // ---- single-cycle FUs (combinational, no ready/consume), one instance per unit ----
  for (genvar i = 0; i < ALU_NUM; i++) begin : g_alu
    alu u_alu (
      .ctl(exu2fu_alu_ctl[i]),
      .opa(exu2fu_alu_opa[i]), .opb(exu2fu_alu_opb[i]),
      .result(fu_alu_result[i])
    );
  end

  for (genvar i = 0; i < BRU_NUM; i++) begin : g_bru
    bru u_bru (
      .op(exu2fu_bru_op[i]), .func3(exu2fu_bru_func3[i]), .src1_en(exu2fu_bru_src1_en[i]),
      .src1_rdata(exu2fu_bru_src1_rdata[i]), .src2_rdata(exu2fu_bru_src2_rdata[i]),
      .pc(exu2fu_bru_pc[i]), .imm(exu2fu_bru_imm[i]), .ftq_pred_taken(exu2fu_bru_ftq_pred_taken[i]),
      .ftq_is_rvc(exu2fu_bru_ftq_is_rvc[i]), .ftq_next_pc(exu2fu_bru_ftq_next_pc[i]),
      .br_taken(fu_bru_br_taken[i]), .mispred(fu_bru_mispred[i]),
      .diag_val(fu_bru_diag_val[i]), .result(fu_bru_result[i])
    );
  end

  // address-generation units: load AGUs first, then store-address AGUs
  for (genvar i = 0; i < LSU_AGU_COUNT; i++) begin : g_agu
    agu u_agu (.src1_rdata(exu2fu_agu_src1_rdata[i]), .imm(exu2fu_agu_imm[i]), .result(fu_agu_result[i]));
  end

  for (genvar i = 0; i < LSU_SDU_COUNT; i++) begin : g_sdu
    sdu u_sdu (
      .src2_rdata(exu2fu_sdu_src2_rdata[i]),
      .result(fu_sdu_result[i])
    );
  end

  // The CSR FU (fu_idx 2) has no data path (impl_compute is empty, result 0, read data is muxed in by exu_ctrl)
  // and is handled directly by exu_ctrl: csr_fu is therefore not instantiated.

  // ---- multi-cycle FUs. exu_ctrl numbers them in Exu::units order {MUL(0), DIV(3), MUL(5)}.
  localparam int MC_MUL [MUL_NUM] = '{0, 2};
  localparam int MC_DIV [DIV_NUM] = '{1};

  // MUL: result/dest/rob come back from the FU's own pipeline (it keeps the instruction in flight).
  for (genvar i = 0; i < MUL_NUM; i++) begin : g_mul
    localparam int M = MC_MUL[i];
    mul_unit u_mul (
      .clk(clk), .rst_n(rst_n), .en(exu2fu_mc_en[M]),
      .flush_all(exu2fu_flush_all), .flush_br(exu2fu_flush_br),
      .flush_rob_idx(exu2fu_flush_rob_idx), .flush_rob_flag(exu2fu_flush_rob_flag),
      .func3(exu2fu_mc_func3[M][1:0]), .is_word(exu2fu_mc_is_word[M]),
      .is_clmul(exu2fu_mc_is_clmul[M]),
      .src1_rdata(exu2fu_mc_src1_rdata[M]), .src2_rdata(exu2fu_mc_src2_rdata[M]),
      .rob_idx(exu2fu_mc_rob_idx[M]), .rob_flag(exu2fu_mc_rob_flag[M]),
      .dest_preg(exu2fu_mc_dest_preg[M]), .dest_en(exu2fu_mc_dest_en[M]),
      .complete(fu_mc_complete[M]), .result(fu_mc_result[M]),
      .done_rob_idx(fu_mc_rob_idx[M]), .done_rob_flag(fu_mc_rob_flag[M]),
      .done_dest_preg(fu_mc_dest_preg[M]), .done_dest_en(fu_mc_dest_en[M])
    );
  end

  logic div_wake_valid [DIV_NUM];
  logic [PRF_IDX_WIDTH-1:0] div_wake_preg [DIV_NUM];
  for (genvar i = 0; i < DIV_NUM; i++) begin : g_div
    localparam int M = MC_DIV[i];
    div_unit u_div (
      .clk(clk), .rst_n(rst_n), .en(exu2fu_mc_en[M]),
      .flush_all(exu2fu_flush_all), .flush_br(exu2fu_flush_br),
      .flush_rob_idx(exu2fu_flush_rob_idx), .flush_rob_flag(exu2fu_flush_rob_flag),
      .func3(exu2fu_mc_func3[M][1:0]), .is_word(exu2fu_mc_is_word[M]),
      .src1_rdata(exu2fu_mc_src1_rdata[M]), .src2_rdata(exu2fu_mc_src2_rdata[M]),
      .rob_idx(exu2fu_mc_rob_idx[M]), .rob_flag(exu2fu_mc_rob_flag[M]),
      .dest_preg(exu2fu_mc_dest_preg[M]), .dest_en(exu2fu_mc_dest_en[M]),
      .complete(fu_mc_complete[M]),
      .wb_in2(div_wb_in2[i]), .wake_valid(div_wake_valid[i]), .wake_preg(div_wake_preg[i]),
      .result(fu_mc_result[M]), .done_rob_idx(fu_mc_rob_idx[M]), .done_rob_flag(fu_mc_rob_flag[M]),
      .done_dest_preg(fu_mc_dest_preg[M]), .done_dest_en(fu_mc_dest_en[M])
    );
  end
  assign exe2iss_div_wb_in2     = !rob_bcast_flush && div_wb_in2[0];
  assign exe2iss_div_wake_valid = !rob_bcast_flush && div_wake_valid[0];
  assign exe2iss_div_wake_preg  = div_wake_preg[0];

  logic [N_FPU-1:0]         fp_due_now_v, fp_due_next_v;
  logic [N_FPU-1:0]         f2i_due_now_v, f2i_due_next_v;
  logic [1:0]               fp_due_now_b  [N_FPU];
  logic [1:0]               fp_due_next_b [N_FPU];
  logic [N_FPU-1:0]         fp_fdiv_byp_v;
  logic [PRF_IDX_WIDTH-1:0] fp_fdiv_byp_p [N_FPU];

  for (genvar r = 0; r < N_FPU; r++) begin : g_unit
    localparam int KIND        = xc_fu_kind(xc_fp_fu(r));
    localparam bit IS_F2I_PORT = (xc_fu_port(xc_fp_fu(r)) == ISSUE_WIDTH - 1);
    logic [63:0] fresult;
    assign fu_fp_result[r] = XLEN_BITS'(fresult);
    assign fu_fp_fresult[r] = fresult;
    if (KIND == XC_K_FDIV) begin : g_div
      logic fdiv_wb_next, fdiv_next_killed;
      fp_div_unit u_fp (
        .clk(clk), .rst_n(rst_n), .en(exu2fu_fp_en[r]),
        .flush_all(exu2fu_flush_all), .flush_br(exu2fu_flush_br),
        .flush_rob_idx(exu2fu_flush_rob_idx), .flush_rob_flag(exu2fu_flush_rob_flag),
        .func3(exu2fu_fp_func3[r]),
        .func7(exu2fu_fp_func7[r]), .imm(exu2fu_fp_imm[r]), .src1_rdata(exu2fu_fp_src1_rdata[r]),
        .fsrc1(exu2fu_fp_fsrc1[r]), .fsrc2(exu2fu_fp_fsrc2[r]), .fsrc3(exu2fu_fp_fsrc3[r]), .frm(csr2exe_frm),
        .rob_idx(exu2fu_fp_rob_idx[r]), .rob_flag(exu2fu_fp_rob_flag[r]),
        .dest_preg(exu2fu_fp_dest_preg[r]), .dest_en(exu2fu_fp_dest_en[r]),
        .complete(fu_fp_complete[r]), .fresult(fresult),
        .fflags(fu_fp_fflags[r]), .illegal(fu_fp_illegal[r]),
        .done_rob_idx(fu_fp_rob_idx[r]), .done_rob_flag(fu_fp_rob_flag[r]),
        .done_dest_preg(fu_fp_dest_preg[r]), .done_dest_en(fu_fp_dest_en[r]),
        .wb_next(fdiv_wb_next),
        .due_now_fp(fp_due_now_v[r]), .due_now_bank(fp_due_now_b[r]),
        .due_next_fp(fp_due_next_v[r]), .due_next_bank(fp_due_next_b[r])
      );
      assign f2i_due_now_v[r]  = 1'b0;
      assign f2i_due_next_v[r] = 1'b0;
      assign fdiv_next_killed = exu2id_mispred && !rob_bcast_flush &&
                                ttg_rob_younger(fu_fp_rob_idx[r], fu_fp_rob_flag[r],
                                                exu2id_redirect_rob_idx, exu2id_redirect_rob_flag);
      assign fp_fdiv_byp_v[r] = fdiv_wb_next && !fdiv_next_killed && fu_fp_dest_en[r] &&
                                (fu_fp_dest_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE));
      assign fp_fdiv_byp_p[r] = fu_fp_dest_preg[r];
    end else begin : g_pipe
      localparam int U_LAT = (KIND == XC_K_FMA) ? FP_FMA_LAT : (KIND == XC_K_FMISC) ? FP_MISC_LAT : FP_I2F_LAT;
      /* verilator lint_off UNUSEDSIGNAL */   // waiver: LAT=2 units use slot exu2fu_fp_occ_*; non-Port15 ignore f2i
      logic pipe_due_next_v, pipe_due_now_f2i, pipe_due_next_f2i;
      logic [1:0] pipe_due_next_b;
      /* verilator lint_on UNUSEDSIGNAL */
      fp_pipe_unit #(
        .LAT(U_LAT),
        .MODE((KIND == XC_K_FMA) ? 0 : (KIND == XC_K_FMISC) ? 1 : 2)
      ) u_fp (
        .clk(clk), .rst_n(rst_n), .en(exu2fu_fp_en[r]),
        .flush_all(exu2fu_flush_all), .flush_br(exu2fu_flush_br),
        .flush_rob_idx(exu2fu_flush_rob_idx), .flush_rob_flag(exu2fu_flush_rob_flag),
        .func3(exu2fu_fp_func3[r]),
        .imm(exu2fu_fp_imm[r]), .src1_rdata(exu2fu_fp_src1_rdata[r]),
        .fsrc1(exu2fu_fp_fsrc1[r]), .fsrc2(exu2fu_fp_fsrc2[r]), .fsrc3(exu2fu_fp_fsrc3[r]), .frm(csr2exe_frm),
        .rob_idx(exu2fu_fp_rob_idx[r]), .rob_flag(exu2fu_fp_rob_flag[r]),
        .dest_preg(exu2fu_fp_dest_preg[r]), .dest_en(exu2fu_fp_dest_en[r]),
        .complete(fu_fp_complete[r]), .fresult(fresult),
        .fflags(fu_fp_fflags[r]), .illegal(fu_fp_illegal[r]),
        .done_rob_idx(fu_fp_rob_idx[r]), .done_rob_flag(fu_fp_rob_flag[r]),
        .done_dest_preg(fu_fp_dest_preg[r]), .done_dest_en(fu_fp_dest_en[r]),
        .due_now_fp(fp_due_now_v[r]), .due_now_f2i(pipe_due_now_f2i), .due_now_bank(fp_due_now_b[r]),
        .due_next_fp(pipe_due_next_v), .due_next_f2i(pipe_due_next_f2i), .due_next_bank(pipe_due_next_b)
      );
      assign fp_due_next_v[r]  = (U_LAT == 2) ? exu2fu_fp_occ_fp[r]   : pipe_due_next_v;
      assign fp_due_next_b[r]  = (U_LAT == 2) ? exu2fu_fp_occ_bank[r] : pipe_due_next_b;
      assign f2i_due_now_v[r]  = IS_F2I_PORT ? pipe_due_now_f2i : 1'b0;
      assign f2i_due_next_v[r] = IS_F2I_PORT ? ((U_LAT == 2) ? exu2fu_fp_occ_int[r] : pipe_due_next_f2i) : 1'b0;
      assign fp_fdiv_byp_v[r]  = 1'b0;
      assign fp_fdiv_byp_p[r]  = '0;
    end
  end

  // Aggregate pure-FF per-write-bank FPU & Port-15 F2I due counts (only real FP-writeback FUs, NO AGU!)
  always_comb begin
    for (int b = 0; b < FPRF_WR_BANK_NUM; b++) begin
      logic [3:0] cn_now, cn_nxt;
      cn_now = '0;
      cn_nxt = '0;
      for (int r = 0; r < N_FPU; r++) begin
        if (fp_due_now_v[r]  && (fp_due_now_b[r]  == 2'(b))) cn_now = cn_now + 4'd1;
        if (fp_due_next_v[r] && (fp_due_next_b[r] == 2'(b))) cn_nxt = cn_nxt + 4'd1;
      end
      exu_fpu_due_now_bank[b]  = (cn_now >= 4'd2) ? 2'd2 : cn_now[1:0];
      exu_fpu_due_next_bank[b] = (cn_nxt >= 4'd2) ? 2'd2 : cn_nxt[1:0];
    end
    exu_f2i_due_now_bank  = '0;
    exu_f2i_due_next_bank = '0;
    for (int b = 0; b < PRF_BANK_NUM; b++) begin
      for (int r = 0; r < N_FPU; r++) begin
        if (f2i_due_now_v[r]  && (fp_due_now_b[r]  == 2'(b))) exu_f2i_due_now_bank[b]  = 1'b1;
        if (f2i_due_next_v[r] && (fp_due_next_b[r] == 2'(b))) exu_f2i_due_next_bank[b] = 1'b1;
      end
    end
    exu_fdiv_byp_next_v    = |fp_fdiv_byp_v;
    exu_fdiv_byp_next_preg = '0;
    for (int r = 0; r < N_FPU; r++) begin
      if (fp_fdiv_byp_v[r]) exu_fdiv_byp_next_preg = exu_fdiv_byp_next_preg | fp_fdiv_byp_p[r];
    end
  end

`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert ($countones(fp_due_now_v) <= FPRF_FPU_WR_PORTS)
      else $error("[exu] pure-FF fp_due_now_v count=%0d > FPRF_FPU_WR_PORTS=%0d",
                  $countones(fp_due_now_v), FPRF_FPU_WR_PORTS);
    assert ($countones(fp_due_next_v) <= FPRF_FPU_WR_PORTS)
      else $error("[exu] pure-FF fp_due_next_v count=%0d > FPRF_FPU_WR_PORTS=%0d",
                  $countones(fp_due_next_v), FPRF_FPU_WR_PORTS);
    assert ($onehot0(f2i_due_now_v) && $onehot0(f2i_due_next_v))
      else $error("[exu] v4a_2p2_lsu2 multiple F2I due bits: now=%b next=%b",
                  f2i_due_now_v, f2i_due_next_v);
  end
`endif

endmodule

`default_nettype wire
