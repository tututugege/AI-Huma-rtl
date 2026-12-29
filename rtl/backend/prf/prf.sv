// Ref: back-end/Prf.cpp  class Prf  (reference model commit 2f31e8d)
`default_nettype none

// Physical register file: storage, write-back stage, operand read with bypass, FTQ PC read ports, load wake-up.
module prf
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
  import isu_pkg::isu_uop_t;
  import exu_ctrl_pkg::xc_inst_t;
  import exu_ctrl_pkg::xc_prf_wb_t;
  import exu_ctrl_pkg::xc_vio_req_t;
  import ttg_util_pkg::ttg_rob_younger;
#(
  parameter bit USE_SEP_WB_BOX = 1'b0
) (
  input  logic                          clk,
  input  logic                          rst_n,
  input  logic                          dec_bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0]      dec_bcast_redirect_rob_idx,
  input  logic                          dec_bcast_redirect_rob_flag,
  input  logic                          rob_bcast_flush,
  input  logic                          rob_flush_keep_head,
  input  logic [ROB_IDX_WIDTH-1:0]      rob_flush_head_idx,
  input  logic                          rob_flush_head_flag,
  input  logic [ROB_IDX_WIDTH-1:0]      rob_head_tag_idx,
  input  logic                          rob_head_tag_flag,
  input  logic [COMMIT_WIDTH-1:0]       ren2prf_reclaim_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      ren2prf_reclaim_preg [COMMIT_WIDTH],
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: non-FP skips src3_lsubyp; INT pre-folded into rf_req_valid
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_raw_valid,
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_src1_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_src2_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_src3_lsubyp,
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_src1_wbbyp,
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_src2_wbbyp,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [ISSUE_WIDTH-1:0]        iss2prf_valid,
  input  isu_uop_t                      iss2prf_uop         [ISSUE_WIDTH],
  input  logic [ALU_NUM-1:0]            iss2prf_src1_byp    [ISSUE_WIDTH],
  input  logic [ALU_NUM-1:0]            iss2prf_src2_byp    [ISSUE_WIDTH],
  input  logic [2*ALU_NUM+LSU_AGU_COUNT+LSU_SDU_COUNT-1:0] iss2prf_rf_req_valid,
  input  logic [2*ALU_NUM+LSU_AGU_COUNT+LSU_SDU_COUNT-1:0][PRF_BANK_NUM-1:0] iss2prf_bank_oh,
  input  logic [ALU_NUM-1:0]            iss2prf_pair_eq,
  // Pure-FF next-cycle FDIV live bypass from u_exu (pre-decoded into pure-FF fp_byp_mask_q)
  input  logic                          exu2prf_fdiv_byp_next_v,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: upper bit [8] is always 1 when exu2prf_fdiv_byp_next_v
  input  logic [PRF_IDX_WIDTH-1:0]      exu2prf_fdiv_byp_next_preg,
  /* verilator lint_on UNUSEDSIGNAL */
  input  xc_prf_wb_t                    exe2prf          [WB_LANES],
  // LSU write-back requests of this cycle as a bypass source (speculative L2 load wake-up)
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_byp_valid,
  input  logic [PRF_IDX_WIDTH-1:0]      lsu_byp_dest_preg [LSU_LOAD_WB_WIDTH],
  input  logic [XLEN_BITS-1:0]          lsu_byp_result    [LSU_LOAD_WB_WIDTH],
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_byp_is_w,
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_byp_is_h,
`ifdef VERILATOR
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_wb_is_w = '0,
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_wb_is_h = '0,
`else
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_wb_is_w,
  input  logic [LSU_LOAD_WB_WIDTH-1:0]  lsu_wb_is_h,
`endif
  input  logic [XLEN_BITS-1:0]          ftq_prf_pc_resp_pc [FTQ_PRF_PC_PORT_NUM],
  input  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_pred_taken,
  input  logic [FTQ_PRF_PC_PORT_NUM-1:0] ftq_prf_pc_resp_is_rvc,
  input  logic [XLEN_BITS-1:0]          ftq_prf_pc_resp_next_pc [FTQ_PRF_PC_PORT_NUM],
  output logic [FTQ_IDX_WIDTH-1:0]      ftq_prf_pc_req_ftq_idx [FTQ_PRF_PC_PORT_NUM],
  output logic [FTQ_OFFSET_WIDTH-1:0]   ftq_prf_pc_req_ftq_offset [FTQ_PRF_PC_PORT_NUM],
  output logic [LSU_LOAD_WB_WIDTH-1:0]  prf_awake_wake_valid,
  output logic [PRF_IDX_WIDTH-1:0]      prf_awake_wake_preg [LSU_LOAD_WB_WIDTH],
  output logic [ISSUE_WIDTH-1:0]        prf2iss_rf_cancel,
  output logic                          prf2ren_hi_low,
  output logic [DECODE_WIDTH:1]         prf2ren_hi_ge,
  output xc_vio_req_t                   prf2rob_hi_ovf_vio,
  output logic [ISSUE_WIDTH-1:0]        prf2exe_valid,
  output xc_inst_t                      prf2exe_uop [ISSUE_WIDTH],
  output logic [CSR_IDX_WIDTH-1:0]      prf2exe_csr_idx
`ifdef RVFI
`ifndef SYNTHESIS
  ,
  input  logic [PRF_IDX_WIDTH-1:0]      rvfi_rd_preg  [COMMIT_WIDTH],
  output logic [XLEN_BITS-1:0]          rvfi_rd_rdata [COMMIT_WIDTH]
`endif
`endif
);

  localparam int NIP = ISSUE_WIDTH;
  localparam int WL  = WB_LANES;

  logic [WL-1:0]             exe_valid_vec, exe_dest_en_vec, exe_is_load_vec, exe_rob_flag_vec, exe_use_fres;
  logic [PRF_IDX_WIDTH-1:0]  exe_dest_preg [WL];
  logic [XLEN_BITS-1:0]      exe_result    [WL];
  logic [XLEN_BITS-1:0]      exe_fresult   [WL];
  logic [ROB_IDX_WIDTH-1:0]  exe_rob_idx   [WL];
  logic [WL-1:0]             wb_wen_q, wb_int_wen_q, wb_is_wide_q;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only [WB_LD_BASE +: LSU_LOAD_WB_WIDTH] can be loads
  logic [WL-1:0]             wb_is_load_q;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [PRF_IDX_WIDTH-1:0]  wb_dest_preg_q [WL];
  logic [XLEN_BITS-1:0]      wb_result_q    [WL];
  logic [ROB_IDX_WIDTH-1:0]  wb_rob_idx_q   [WL];
  logic [WL-1:0]             wb_rob_flag_q;

  function automatic bit lane_is_fp(int i);
    return i >= IQ_FP_PORT_BASE;
  endfunction
  function automatic bit lane_is_agu(int i);
    return (i >= IQ_AGU_PORT_BASE) && (i < IQ_AGU_PORT_BASE + LSU_AGU_COUNT);
  endfunction
  function automatic bit lane_is_std(int i);
    return (i >= IQ_STD_PORT_BASE) && (i < IQ_STD_PORT_BASE + LSU_SDU_COUNT);
  endfunction
  function automatic bit int_rd_need(int s, int i);
    if (lane_is_fp(i)) return 1'b0;
    if (s == 0) return !lane_is_std(i);  // STD0 AMO src1 borrows STD1's single INT read port (AMO is serializing)
    return !lane_is_agu(i);
  endfunction
  function automatic int int_rd_count();
    int n = 0;
    for (int s = 0; s < 2; s++)
      for (int i = 0; i < NIP; i++) n += int'(int_rd_need(s, i));
    return n;
  endfunction
  // Fixed static priority order for 4-Bank x 4R/bank INT PRF arbitration (matches trace-model Exu::ready):
  //   0..1: Port 4 (BRU+ALU), 2..3: Port 5 (BRU+ALU), 4..11: Port 0..3 (ALU),
  //   12..16: AGU Port 6..10 (src1), 17: STD0 (src2), 18: STD1 (src2) / STD0 AMO (src1)
  function automatic int int_rd_idx(int s, int i);
    if (i == IQ_BR_PORT_BASE)     return s;
    if (i == IQ_BR_PORT_BASE + 1) return 2 + s;
    if (i < IQ_BR_PORT_BASE)      return 4 + 2 * i + s;
    if (lane_is_agu(i))           return 2 * ALU_NUM + (i - IQ_AGU_PORT_BASE);
    if (i == IQ_STD_PORT_BASE)    return 2 * ALU_NUM + LSU_AGU_COUNT;
    return 2 * ALU_NUM + LSU_AGU_COUNT + 1;
  endfunction

  localparam int N_INT_RD = int_rd_count();
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(PRF_BANK_NUM);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;
  localparam int BANK_TOT = PRF_BANK_NUM * PRF_BANK_RD_PORTS;

  /* verilator lint_off UNUSEDSIGNAL */   // waiver: pre-folded into iss2prf_rf_req_valid (SVA-checked)
  logic [N_INT_RD-1:0]       int_rd_raw_v;
  logic [N_INT_RD-1:0]       int_rd_lsubyp;
  logic [N_INT_RD-1:0]       int_rd_wbbyp;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [N_INT_RD-1:0]       int_rd_en;
  logic [PRF_IDX_WIDTH-1:0]  int_rd_preg    [N_INT_RD];
  logic [INT_W-1:0]          int_rd_preg_lo [N_INT_RD];
  logic [ALU_NUM-1:0]        int_rd_byp     [N_INT_RD];
  logic [XLEN_BITS-1:0]      int_rdata      [N_INT_RD];
  logic [XLEN_BITS-1:0]      src1_rdata     [NIP];
  logic [XLEN_BITS-1:0]      src2_rdata     [NIP];
  logic [XLEN_BITS-1:0]      lane_src1   [NIP];
  logic [XLEN_BITS-1:0]      lane_src2   [NIP];
  logic [FW-1:0]             fsrc1       [NIP];
  logic [FW-1:0]             fsrc2       [NIP];
  logic [FW-1:0]             fsrc3       [NIP];
  logic [XLEN_BITS-1:0]      lane_pc     [NIP];
  logic [NIP-1:0]            lane_pred_taken;
  logic [NIP-1:0]            lane_is_rvc;
  logic [XLEN_BITS-1:0]      lane_next_pc [NIP];

  function automatic bit wl_fpu(int l);
    return (l >= WB_FP_BASE) || (l < WB_LD_BASE && isu_pkg::port_has(isu_pkg::MASK_FPD, IQ_ALU_PORT_BASE + l));
  endfunction
  function automatic logic [WL-1:0] wb_int_res_mask();
    logic [WL-1:0] m = '0;
    for (int l = 0; l < WB_FP_BASE; l++) m[l] = 1'b1;
    m[WL - 1] = 1'b1;
    return m;
  endfunction
  localparam logic [WL-1:0] WB_INT_RES_MASK = wb_int_res_mask();

  for (genvar l = 0; l < WL; l++) begin : g_wl
    assign exe_valid_vec[l]    = exe2prf[l].valid;
    assign exe_dest_en_vec[l]  = exe2prf[l].dest_en;
    assign exe_is_load_vec[l]  = exe2prf[l].op == dis_pkg::UOP_LOAD;
    assign exe_dest_preg[l]    = exe2prf[l].dest_preg;
    assign exe_result[l]       = exe2prf[l].result;
    assign exe_fresult[l]      = exe2prf[l].fresult;
    assign exe_use_fres[l]     = wl_fpu(l) && WB_INT_RES_MASK[l] &&
                                 (exe2prf[l].dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE));
    assign exe_rob_idx[l]      = exe2prf[l].rob_idx;
    assign exe_rob_flag_vec[l] = exe2prf[l].rob_flag;
  end

  assign prf2exe_valid   = iss2prf_valid & ~prf2iss_rf_cancel;
  assign prf2exe_csr_idx = iss2prf_uop[IQ_ALU_PORT_BASE].csr_idx;

  for (genvar i = 0; i < NIP; i++) begin : g_lane
    if (int_rd_need(0, i)) begin : g_own_s1
      localparam int R0 = int_rd_idx(0, i);
      assign int_rd_raw_v[R0]  = iss2prf_raw_valid[i];
      assign int_rd_en[R0]     = iss2prf_uop[i].src1_en;
      assign int_rd_preg[R0]   = iss2prf_uop[i].src1_preg;
      assign int_rd_byp[R0]    = iss2prf_src1_byp[i];
      assign int_rd_lsubyp[R0] = iss2prf_src1_lsubyp[i];
      assign int_rd_wbbyp[R0]  = iss2prf_src1_wbbyp[i];
      assign src1_rdata[i]     = int_rdata[R0];
      assign lane_src1[i]      = src1_rdata[i];
    end else begin : g_no_s1
      assign src1_rdata[i]   = '0;
      assign lane_src1[i]    = '0;
    end
    if (int_rd_need(1, i)) begin : g_own_s2
      localparam int R1 = int_rd_idx(1, i);
      assign int_rd_raw_v[R1]  = iss2prf_raw_valid[i];
      assign int_rd_en[R1]     = iss2prf_uop[i].src2_en;
      assign int_rd_preg[R1]   = iss2prf_uop[i].src2_preg;
      assign int_rd_byp[R1]    = iss2prf_src2_byp[i];
      assign int_rd_lsubyp[R1] = iss2prf_src2_lsubyp[i];
      assign int_rd_wbbyp[R1]  = iss2prf_src2_wbbyp[i];
      assign src2_rdata[i]     = int_rdata[R1];
    end else begin : g_no_s2
      assign src2_rdata[i]   = '0;
    end
    if (lane_is_std(i)) begin : g_std_src2
      assign lane_src2[i] = iss2prf_uop[i].src2_fp ? XLEN_BITS'(fsrc2[i]) : src2_rdata[i];
    end else begin : g_int_src2
      assign lane_src2[i] = src2_rdata[i];
    end
    assign prf2exe_uop[i] = '{
      pc:             lane_pc[i],
      ftq_pred_taken: lane_pred_taken[i],
      ftq_is_rvc:     lane_is_rvc[i],
      ftq_next_pc:    lane_next_pc[i],
      dest_preg:      iss2prf_uop[i].dest_preg,
      src1_rdata:     lane_src1[i],
      src2_rdata:     lane_src2[i],
      fsrc1:          fsrc1[i],
      fsrc2:          fsrc2[i],
      fsrc3:          fsrc3[i],
      ftq_idx:        iss2prf_uop[i].ftq_idx,
      ftq_offset:     iss2prf_uop[i].ftq_offset,
      is_atomic:      iss2prf_uop[i].is_atomic,
      dest_en:        iss2prf_uop[i].dest_en,
      src1_en:        iss2prf_uop[i].src1_en,
      src1_is_pc:     iss2prf_uop[i].src1_is_pc,
      src2_is_imm:    iss2prf_uop[i].src2_is_imm,
      is_word:        iss2prf_uop[i].is_word,
      func3:          iss2prf_uop[i].func3,
      func7:          iss2prf_uop[i].func7,
      imm:            iss2prf_uop[i].imm,
      rob_idx:        iss2prf_uop[i].rob_idx,
      stq_idx:        iss2prf_uop[i].stq_idx,
      stq_flag:       iss2prf_uop[i].stq_flag,
      ldq_idx:        iss2prf_uop[i].ldq_idx,
      rob_flag:       iss2prf_uop[i].rob_flag,
      op:             iss2prf_uop[i].op
    };
  end

  logic [XLEN_BITS-1:0] int_exu_res [ALU_NUM];
  for (genvar k = 0; k < ALU_NUM; k++) begin : g_int_exu
    assign int_exu_res[k] = exe2prf[WB_ALU_BASE + k].result;
  end

  // ---- write-back stage (F14b/c + S6a: pre-register wb_is_wide_q & INT rob_idx/flag on WB_INT_RES_MASK) ----
  prf_wb_pipe #(
    .LANES       (WL),
    .HAS_INT_RES (WB_INT_RES_MASK),
    .HAS_LD_ROB  (WB_INT_RES_MASK)
  ) u_wb_pipe (
    .clk, .rst_n,
    .flush            (rob_bcast_flush),
    .bcast_mispred    (dec_bcast_mispred),
    .bcast_rob_idx    (dec_bcast_redirect_rob_idx),
    .bcast_rob_flag   (dec_bcast_redirect_rob_flag),
    .exe_valid        (exe_valid_vec),
    .exe_dest_en      (exe_dest_en_vec),
    .exe_is_load      (exe_is_load_vec),
    .exe_use_fres     (exe_use_fres),
    .exe_dest_preg    (exe_dest_preg),
    .exe_result       (exe_result),
    .exe_fresult      (exe_fresult),
    .exe_rob_idx      (exe_rob_idx),
    .exe_rob_flag     (exe_rob_flag_vec),
    .wb_wen_q, .wb_int_wen_q, .wb_is_wide(wb_is_wide_q), .wb_is_load_q, .wb_dest_preg_q,
    .wb_result(wb_result_q), .wb_rob_idx(wb_rob_idx_q), .wb_rob_flag(wb_rob_flag_q)
  );

  // ---- register file + write ports (only INT-writing lanes: ALU + LD + last FP port) ----
  localparam int INT_WL = WB_FP_BASE + 1;
  logic [INT_WL-1:0]        int_wb_wen, int_wb_is_wide, int_wb_rob_flag;
  logic [PRF_IDX_WIDTH-1:0] int_wb_dest_preg [INT_WL];
  logic [XLEN_BITS-1:0]     int_wb_result    [INT_WL];
  logic [ROB_IDX_WIDTH-1:0] int_wb_rob_idx   [INT_WL];
  for (genvar l = 0; l < WB_FP_BASE; l++) begin : g_int_wb_lo
    assign int_wb_wen[l]       = wb_int_wen_q[l];
    assign int_wb_is_wide[l]   = wb_is_wide_q[l];
    assign int_wb_dest_preg[l] = wb_dest_preg_q[l];
    assign int_wb_result[l]    = wb_result_q[l];
    assign int_wb_rob_idx[l]   = wb_rob_idx_q[l];
    assign int_wb_rob_flag[l]  = wb_rob_flag_q[l];
  end
  assign int_wb_wen[WB_FP_BASE]       = wb_int_wen_q[WL - 1];
  assign int_wb_is_wide[WB_FP_BASE]   = wb_is_wide_q[WL - 1];
  assign int_wb_dest_preg[WB_FP_BASE] = wb_dest_preg_q[WL - 1];
  assign int_wb_result[WB_FP_BASE]    = wb_result_q[WL - 1];
  assign int_wb_rob_idx[WB_FP_BASE]   = wb_rob_idx_q[WL - 1];
  assign int_wb_rob_flag[WB_FP_BASE]  = wb_rob_flag_q[WL - 1];

  // ---- 4-Bank x 4R/bank INT PRF arbitration, banked read, and bypass ----
  localparam int N_RD_GRP = 4;
  logic [INT_WL-1:0]                      int_wb_hits  [N_INT_RD];
  logic [N_INT_RD-1:0]                    rf_req_valid, rf_req_ok;
  logic [BANK_TOT*ROW_LO_N-1:0]           bank_rd_lo;
  logic [BANK_TOT*ROW_HI_N-1:0]           bank_rd_hi;
  logic [BANK_TOT*N_INT_RD-1:0]           bank_rd_grant;
  logic [N_RD_GRP*BANK_TOT*XLEN_BITS-1:0] bank_rd_data;
  logic [XLEN_BITS-1:0]                   bank_rd_flat [N_RD_GRP][BANK_TOT];
  logic [BANK_TOT-1:0]                    rf_rd_sel    [N_INT_RD];

  // Domain-split LSU bypass valid mask for FP (INT bypass uses raw lsu_byp_valid + src_preg < PRF_NUM)
  logic [LSU_LOAD_WB_WIDTH-1:0] lsu_byp_fp_v;
  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_lsub_dom
    assign lsu_byp_fp_v[k]  = lsu_byp_valid[k] && (lsu_byp_dest_preg[k] >= PRF_IDX_WIDTH'(FP_TAG_BASE));
  end

  for (genvar r = 0; r < N_INT_RD; r++) begin : g_rf_qual
    always_comb begin
      for (int l = 0; l < INT_WL; l++)
        int_wb_hits[r][l] = int_wb_wen[l] && (int_wb_dest_preg[l][INT_W-1:0] == int_rd_preg[r][INT_W-1:0]) &&
                            (int_rd_preg[r] < PRF_IDX_WIDTH'(PRF_NUM));
    end
    assign int_rd_preg_lo[r] = int_rd_preg[r][INT_W-1:0];
    // W7-C: pure-FF pre-registered qualifier from iss_rr_reg (cuts 6-gate rf_req_valid off u_bank_arb entry)
    assign rf_req_valid[r]   = iss2prf_rf_req_valid[r];
  end

  localparam logic [ALU_NUM-1:0] PRE_PAIR_MASK = {ALU_NUM{1'b1}};
  prf_bank_arb #(
    .NREQ          (N_INT_RD),
    .NBANK         (PRF_BANK_NUM),
    .K             (PRF_BANK_RD_PORTS),
    .PAIR_N        (2 * ALU_NUM),
    .AGU_N         (LSU_AGU_COUNT),
    .PRE_DEC       (1'b1),
    .PRE_PAIR_MASK (PRE_PAIR_MASK)
  ) u_bank_arb (
    .req_valid   (rf_req_valid),
    .req_preg    (int_rd_preg_lo),
    .req_bank_oh (iss2prf_bank_oh),
    .pair_eq     (iss2prf_pair_eq),
    .bank_rd_lo    (bank_rd_lo),
    .bank_rd_hi    (bank_rd_hi),
    .bank_rd_grant (bank_rd_grant),
    .rd_sel        (rf_rd_sel),
    .req_ok        (rf_req_ok)
  );

  logic                     hi_ovf_valid;
  logic [ROB_IDX_WIDTH-1:0] hi_ovf_rob_idx;
  logic                     hi_ovf_rob_flag;
  assign prf2rob_hi_ovf_vio = '{
    valid:    hi_ovf_valid,
    rob_idx:  hi_ovf_rob_idx,
    rob_flag: hi_ovf_rob_flag
  };

  prf_regfile #(
    .LANES        (INT_WL),
    .NREG         (PRF_NUM),
    .NBANK        (PRF_BANK_NUM),
    .BANK_NRD     (PRF_BANK_RD_PORTS),
    .PRE_IN_RANGE (1'b1),
    .PRE_HI_SEL   (1'b1),
    .BANKED_5W    (1'b1),
    .NREQ         (N_INT_RD),
    .N_RD_GRP     (N_RD_GRP)
  ) u_regfile (
    .clk, .rst_n,
    .rob_flush_q                (rob_bcast_flush),
    .rob_flush_keep_head_q      (rob_flush_keep_head),
    .rob_flush_head_idx_q       (rob_flush_head_idx),
    .rob_flush_head_flag_q      (rob_flush_head_flag),
    .rob_head_idx_q             (rob_head_tag_idx),
    .rob_head_flag_q            (rob_head_tag_flag),
    .dec_bcast_mispred          (dec_bcast_mispred),
    .dec_bcast_redirect_rob_idx (dec_bcast_redirect_rob_idx),
    .dec_bcast_redirect_rob_flag(dec_bcast_redirect_rob_flag),
    .reclaim_valid              (ren2prf_reclaim_valid),
    .reclaim_preg               (ren2prf_reclaim_preg),
    .wb_wen                     (int_wb_wen),
    .wb_is_wide                 (int_wb_is_wide),
    .wb_dest_preg               (int_wb_dest_preg),
    .wb_result                  (int_wb_result),
    .wb_rob_idx                 (int_wb_rob_idx),
    .wb_rob_flag                (int_wb_rob_flag),
    .bank_rd_lo                 (bank_rd_lo),
    .bank_rd_hi                 (bank_rd_hi),
    .req_preg                   (int_rd_preg_lo),
    .bank_rd_grant              (bank_rd_grant),
    .bank_rd_data               (bank_rd_data),
    .hi_low_q                   (prf2ren_hi_low),
    .hi_ge_q                    (prf2ren_hi_ge),
    .hi_ovf_valid               (hi_ovf_valid),
    .hi_ovf_rob_idx             (hi_ovf_rob_idx),
    .hi_ovf_rob_flag            (hi_ovf_rob_flag)
`ifdef RVFI
`ifndef SYNTHESIS
    ,
    .rvfi_rd_preg  (rvfi_rd_preg),
    .rvfi_rd_rdata (rvfi_rd_rdata)
`endif
`endif
  );

  for (genvar g = 0; g < N_RD_GRP; g++) begin : g_bflat_g
    for (genvar bk = 0; bk < BANK_TOT; bk++) begin : g_bflat
      assign bank_rd_flat[g][bk] = bank_rd_data[(g * BANK_TOT + bk) * XLEN_BITS +: XLEN_BITS];
    end
  end

  // waiver: Port 13 (FP0) cancel is const 0 (K=4 >= 3, SVA-checked)
  /* verilator lint_off UNUSEDSIGNAL */
  logic [ISSUE_WIDTH-1:IQ_STD_PORT_BASE] fp_rf_cancel;
  /* verilator lint_on UNUSEDSIGNAL */

  for (genvar p = 0; p < NIP; p++) begin : g_rf_cn
    if (p == IQ_FP_PORT_BASE) begin : g_fp0
      // K=4 >= 3: FP0 (r=0..2) can NEVER fail 2B x 4R bank arbitration
      assign prf2iss_rf_cancel[p] = 1'b0;
    end else if (lane_is_fp(p)) begin : g_fp
      assign prf2iss_rf_cancel[p] = !rob_bcast_flush && fp_rf_cancel[p];
    end else if (lane_is_std(p)) begin : g_std
      localparam int RS2 = int_rd_idx(1, p);
      assign prf2iss_rf_cancel[p] = !rob_bcast_flush && (!rf_req_ok[RS2] || fp_rf_cancel[p]);
    end else if (int_rd_need(0, p) && int_rd_need(1, p)) begin : g_both
      localparam int R0 = int_rd_idx(0, p);
      localparam int R1 = int_rd_idx(1, p);
      assign prf2iss_rf_cancel[p] = !rob_bcast_flush && (!rf_req_ok[R0] || !rf_req_ok[R1]);
    end else begin : g_s1only
      localparam int R0 = int_rd_idx(0, p);
      assign prf2iss_rf_cancel[p] = !rob_bcast_flush && !rf_req_ok[R0];
    end
  end

  // Balanced INT bypass groups (4 groups x <=5 ports, fo=4-5 per replicated u_regfile readout group)
  for (genvar r = 0; r < N_INT_RD; r++) begin : g_rd
    localparam int RD_GRP = r / 5;
    prf_bypass #(
      .WBL   (INT_WL),
      .EXU_N (ALU_NUM),
      .NBANK (PRF_BANK_NUM),
      .K     (PRF_BANK_RD_PORTS),
      .RF_N  (BANK_TOT)
    ) u_bypass (
      .src_en         (int_rd_en[r]),
      .src_preg       (int_rd_preg[r]),
      .rf_sel         (rf_rd_sel[r]),
      .rf_bank_data   (bank_rd_flat[RD_GRP]),
      .wb_hits        (int_wb_hits[r]),
      .wb_result      (int_wb_result),
      .fu_sel         (int_rd_byp[r]),
      .fu_result      (int_exu_res),
      .lsu_byp_valid  (lsu_byp_valid),
      .lsu_byp_preg   (lsu_byp_dest_preg),
      .lsu_byp_result (lsu_byp_result),
      .rdata          (int_rdata[r])
    );
  end

  // ---- F/D: FP register file (160x64, 10R dead Port 15 fsrc3 pruned -> 2B x 4R read + 4B x 2W_sh_2fpu write) ----
  localparam int FP_LANES = ISSUE_WIDTH - IQ_FP_PORT_BASE;
  localparam int NRD      = 10;  // 0..2: FP0, 3..5: FP1, 6..7: FP2 (no fsrc3), 8: STD0, 9: STD1
  function automatic int wl_fpu_rank(int l);
    int n = 0;
    for (int k = 0; k < l; k++) n += int'(wl_fpu(k));
    return n;
  endfunction

  logic [NRD-1:0]           fp_rd_en;
  logic [PRF_IDX_WIDTH-1:0] fp_rd_preg [NRD];
  logic [FW-1:0]            fp_rd_data [NRD];
  for (genvar i = 0; i < NIP; i++) begin : g_fp_rd
    if (i == IQ_FP_PORT_BASE) begin : g_fp0_lane
      assign fp_rd_en[0]   = iss2prf_uop[i].src1_en && iss2prf_uop[i].src1_fp;
      assign fp_rd_en[1]   = iss2prf_uop[i].src2_en && iss2prf_uop[i].src2_fp;
      assign fp_rd_en[2]   = iss2prf_uop[i].src3_en;
      assign fp_rd_preg[0] = iss2prf_uop[i].src1_preg;
      assign fp_rd_preg[1] = iss2prf_uop[i].src2_preg;
      assign fp_rd_preg[2] = iss2prf_uop[i].src3_preg;
      assign fsrc1[i]      = fp_rd_data[0];
      assign fsrc2[i]      = fp_rd_data[1];
      assign fsrc3[i]      = fp_rd_data[2];
    end else if (i == IQ_FP_PORT_BASE + 1) begin : g_fp1_lane
      assign fp_rd_en[3]   = iss2prf_uop[i].src1_en && iss2prf_uop[i].src1_fp;
      assign fp_rd_en[4]   = iss2prf_uop[i].src2_en && iss2prf_uop[i].src2_fp;
      assign fp_rd_en[5]   = iss2prf_uop[i].src3_en;
      assign fp_rd_preg[3] = iss2prf_uop[i].src1_preg;
      assign fp_rd_preg[4] = iss2prf_uop[i].src2_preg;
      assign fp_rd_preg[5] = iss2prf_uop[i].src3_preg;
      assign fsrc1[i]      = fp_rd_data[3];
      assign fsrc2[i]      = fp_rd_data[4];
      assign fsrc3[i]      = fp_rd_data[5];
    end else if (i == IQ_FP_PORT_BASE + 2) begin : g_fp2_lane
      // Port 15 (FDIV | FMISC): dead fsrc3 pruned (11R -> 10R; SVA asserts !uop[15].src3_en)
      assign fp_rd_en[6]   = iss2prf_uop[i].src1_en && iss2prf_uop[i].src1_fp;
      assign fp_rd_en[7]   = iss2prf_uop[i].src2_en && iss2prf_uop[i].src2_fp;
      assign fp_rd_preg[6] = iss2prf_uop[i].src1_preg;
      assign fp_rd_preg[7] = iss2prf_uop[i].src2_preg;
      assign fsrc1[i]      = fp_rd_data[6];
      assign fsrc2[i]      = fp_rd_data[7];
      assign fsrc3[i]      = '0;
    end else if (lane_is_std(i)) begin : g_std_lane
      localparam int B = 8 + (i - IQ_STD_PORT_BASE);
      assign fp_rd_en[B]   = iss2prf_uop[i].src2_en && iss2prf_uop[i].src2_fp;
      assign fp_rd_preg[B] = iss2prf_uop[i].src2_preg;
      assign fsrc1[i]      = '0;
      assign fsrc2[i]      = fp_rd_data[B];
      assign fsrc3[i]      = '0;
    end else begin : g_other
      assign fsrc1[i] = '0;
      assign fsrc2[i] = '0;
      assign fsrc3[i] = '0;
    end
  end
  localparam int FDIV_LANE = WB_FP_BASE + FP_LANES - 1;
  localparam int FP_BYP_N  = 1 + LSU_LOAD_WB_WIDTH;
  logic [FP_BYP_N-1:0]      fp_byp_wen;
  logic [PRF_IDX_WIDTH-1:0] fp_byp_preg [FP_BYP_N];
  logic [FW-1:0]            fp_byp_fres [FP_BYP_N];
  assign fp_byp_wen[0]  = exe2prf[FDIV_LANE].valid && exe2prf[FDIV_LANE].dest_en;
  assign fp_byp_preg[0] = exe2prf[FDIV_LANE].dest_preg;
  assign fp_byp_fres[0] = exe2prf[FDIV_LANE].fresult;
  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_lsu_fres
    assign fp_byp_wen[1 + k]  = lsu_byp_fp_v[k];
    assign fp_byp_preg[1 + k] = lsu_byp_dest_preg[k];
    assign fp_byp_fres[1 + k] = fp_load_data(lsu_byp_result[k], lsu_byp_is_w[k], lsu_byp_is_h[k]);
  end
`ifndef SYNTHESIS
  int fpu_writes;
  always_comb begin
    fpu_writes = 0;
    for (int l = 0; l < WL; l++)
      if (wl_fpu(l) && wb_wen_q[l] && wb_dest_preg_q[l] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) fpu_writes++;
  end
  always_ff @(posedge clk)
    if (rst_n && fpu_writes > isu_pkg::FP_WB_PORTS)
      $warning("[FPWB] %0d FP-unit register writes in one cycle (t=%0t)", fpu_writes, $time);
  logic [IQ_FP_PORT_BASE-1:0] lsubyp_hit1_chk, lsubyp_hit2_chk;
  logic [N_INT_RD-1:0]        int_wb_any_chk, int_rd_live_chk, rf_req_ref_chk;
  always_comb begin
    for (int p = 0; p < IQ_FP_PORT_BASE; p++) begin
      lsubyp_hit1_chk[p] = 1'b0;
      lsubyp_hit2_chk[p] = 1'b0;
      for (int k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin
        lsubyp_hit1_chk[p] = lsubyp_hit1_chk[p] ||
                             (lsu_byp_valid[k] && (lsu_byp_dest_preg[k] == iss2prf_uop[p].src1_preg));
        lsubyp_hit2_chk[p] = lsubyp_hit2_chk[p] ||
                             (lsu_byp_valid[k] && (lsu_byp_dest_preg[k] == iss2prf_uop[p].src2_preg));
      end
    end
    for (int r = 0; r < N_INT_RD; r++) begin
      int_wb_any_chk[r]  = |int_wb_hits[r];
      int_rd_live_chk[r] = 1'b0;
      rf_req_ref_chk[r]  = int_rd_raw_v[r] && int_rd_en[r] &&
                           (int_rd_preg[r] != '0) && (int_rd_preg[r] < PRF_IDX_WIDTH'(PRF_NUM)) &&
                           !(|int_rd_byp[r]) && !int_rd_lsubyp[r] && !int_rd_wbbyp[r];
    end
    for (int p = 0; p < IQ_FP_PORT_BASE; p++) begin
      if (int_rd_need(0, p)) int_rd_live_chk[int_rd_idx(0, p)] = iss2prf_valid[p];
      if (int_rd_need(1, p)) int_rd_live_chk[int_rd_idx(1, p)] = iss2prf_valid[p];
    end
  end
  always_ff @(posedge clk) if (rst_n) begin
    for (int k = 0; k < ALU_NUM; k++) begin
      if (PRE_PAIR_MASK[k] && rf_req_valid[2*k] && rf_req_valid[2*k + 1]) begin
        assert (iss2prf_pair_eq[k] == (int_rd_preg_lo[2*k] == int_rd_preg_lo[2*k + 1]))
          else $error("prf: W7-C pre-reg pair_eq[%0d]=%0b mismatch", k, iss2prf_pair_eq[k]);
      end
    end
    for (int i = IQ_STD_PORT_BASE; i < IQ_STD_PORT_BASE + LSU_SDU_COUNT; i++)
      if (iss2prf_valid[i] && (iss2prf_uop[i].is_atomic || iss2prf_uop[i].src1_en))
        $error("prf: STD port %0d issued AMO or src1_en uop", i);
    for (int l = WB_FP_BASE; l < WL - 1; l++)
      if (wb_wen_q[l] && wb_dest_preg_q[l] < PRF_IDX_WIDTH'(FP_TAG_BASE))
        $error("prf: FP lane %0d wrote INT preg %0d", l, wb_dest_preg_q[l]);
    for (int r = 0; r < N_INT_RD; r++) begin
      assert (iss2prf_rf_req_valid[r] == rf_req_ref_chk[r])
        else $error("prf: W7-C pre-reg rf_req_valid[%0d]=%0b != ref=%0b",
                    r, iss2prf_rf_req_valid[r], rf_req_ref_chk[r]);
      if (rf_req_ref_chk[r]) begin
        assert (iss2prf_bank_oh[r] == (PRF_BANK_NUM'(1) << int_rd_preg_lo[r][BANK_W-1:0]))
          else $error("prf: W7-C pre-reg bank_oh[%0d]=%b != preg bank %0d",
                      r, iss2prf_bank_oh[r], int_rd_preg_lo[r][BANK_W-1:0]);
      end
      assert ($onehot0(rf_rd_sel[r]))
        else $error("prf: non-onehot0 rf_rd_sel on req %0d: %b", r, rf_rd_sel[r]);
      if (int_rd_live_chk[r] && int_rd_en[r] && (int_rd_preg[r] != '0) &&
          (int_rd_preg[r] < PRF_IDX_WIDTH'(PRF_NUM)) && !(|int_rd_byp[r]) && !int_rd_lsubyp[r]) begin
        assert (int_rd_wbbyp[r] == int_wb_any_chk[r])
          else $error("prf: req %0d wbbyp=%0b != wb_hit=%0b (preg=%0d wb_hits=%b)",
                      r, int_rd_wbbyp[r], int_wb_any_chk[r], int_rd_preg[r], int_wb_hits[r]);
      end
    end
    for (int p = 0; p < IQ_FP_PORT_BASE; p++) begin
      if (iss2prf_valid[p]) begin
        if (iss2prf_uop[p].src1_en && (iss2prf_uop[p].src1_preg != '0) &&
            (iss2prf_uop[p].src1_preg < PRF_IDX_WIDTH'(PRF_NUM)) &&
            iss2prf_src1_lsubyp[p] && !(|iss2prf_src1_byp[p])) begin
          assert (lsubyp_hit1_chk[p])
            else $error("prf: port %0d src1_lsubyp set without lsu_byp hit (preg=%0d)", p, iss2prf_uop[p].src1_preg);
        end
        if (!lane_is_agu(p) && iss2prf_uop[p].src2_en && (iss2prf_uop[p].src2_preg != '0) &&
            (iss2prf_uop[p].src2_preg < PRF_IDX_WIDTH'(PRF_NUM)) &&
            iss2prf_src2_lsubyp[p] && !(|iss2prf_src2_byp[p])) begin
          assert (lsubyp_hit2_chk[p])
            else $error("prf: port %0d src2_lsubyp set without lsu_byp hit (preg=%0d)", p, iss2prf_uop[p].src2_preg);
        end
      end
    end
  end
`endif
  localparam int NLD = LSU_LOAD_WB_WIDTH;
  localparam int NU  = isu_pkg::port_count(isu_pkg::MASK_FPD);
  localparam int NC  = (isu_pkg::FP_WB_PORTS > NU) ? NU : isu_pkg::FP_WB_PORTS;
  localparam int FPL = NLD + NC;
  // F14a: replace 256-FF ld_fres_q[4] with 8-FF ld_box_w_q/ld_box_h_q + upper NaN-box mux off wb_result_q[WB_LD_BASE+k]
  // F14b: lanes 2,3,12 (WB_INT_RES_MASK[l]==1) share wb_result_q[l] instead of duplicating u_fres_q[K]
  logic [NLD-1:0]           ld_box_w_q, ld_box_h_q;
  logic [FW-1:0]            u_fres_val [NU];
  logic [NU-1:0]            u_w;
  logic [PRF_IDX_WIDTH-1:0] u_dest     [NU];
  if (!USE_SEP_WB_BOX) begin : g_unused_wb_box
    logic unused_wbb;
    assign unused_wbb = (^lsu_wb_is_w) ^ (^lsu_wb_is_h);
  end
  for (genvar k = 0; k < NLD; k++) begin : g_ldq
    logic ld_box_w_d, ld_box_h_d;
    // W10-T3 (#21) + Fast Track 3: separate post-lp_wb NaN-box flags for WB-stage FFs (covers WBP FP loads)
    assign ld_box_w_d = USE_SEP_WB_BOX ? (lsu_wb_is_w[k] | lsu_wb_is_h[k]) : (lsu_byp_is_w[k] | lsu_byp_is_h[k]);
    assign ld_box_h_d = USE_SEP_WB_BOX ? lsu_wb_is_h[k] : lsu_byp_is_h[k];
    always_ff @(posedge clk) begin
      ld_box_w_q[k] <= !rst_n ? 1'b0 : ld_box_w_d;
      ld_box_h_q[k] <= !rst_n ? 1'b0 : ld_box_h_d;
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (rst_n && exe2prf[WB_LD_BASE + k].valid && exe2prf[WB_LD_BASE + k].dest_en) begin
      assert (exe2prf[WB_LD_BASE + k].fresult ==
              {ld_box_w_d ? 32'hFFFF_FFFF : exe2prf[WB_LD_BASE + k].result[XLEN_BITS-1:32],
               ld_box_h_d ? 16'hFFFF      : exe2prf[WB_LD_BASE + k].result[31:16],
               exe2prf[WB_LD_BASE + k].result[15:0]})
        else $error("[prf] F14a load lane %0d fresult mismatch res=%h fres=%h is_w=%0b is_h=%0b",
                    k, exe2prf[WB_LD_BASE + k].result, exe2prf[WB_LD_BASE + k].fresult,
                    USE_SEP_WB_BOX ? lsu_wb_is_w[k] : lsu_byp_is_w[k],
                    USE_SEP_WB_BOX ? lsu_wb_is_h[k] : lsu_byp_is_h[k]);
    end
`endif
  end
  for (genvar l = 0; l < WL; l++) begin : g_u
    if (wl_fpu(l)) begin : g_is
      localparam int K = wl_fpu_rank(l);
      if (WB_INT_RES_MASK[l]) begin : g_share_res
        assign u_fres_val[K] = wb_result_q[l];
      end else begin : g_ded_fres
        logic [FW-1:0] fres_q;
        always_ff @(posedge clk) fres_q <= !rst_n ? '0 : exe2prf[l].fresult;
        assign u_fres_val[K] = fres_q;
      end
      assign u_w[K]    = wb_wen_q[l] && (wb_dest_preg_q[l] >= PRF_IDX_WIDTH'(FP_TAG_BASE));
      assign u_dest[K] = wb_dest_preg_q[l];
    end
  end
  logic [FPL-1:0]           fw_wen;
  logic [PRF_IDX_WIDTH-1:0] fw_dest [FPL];
  logic [FW-1:0]            fw_fres [FPL];
  for (genvar k = 0; k < NLD; k++) begin : g_ldw
    assign fw_wen[k]  = wb_wen_q[WB_LD_BASE + k];
    assign fw_dest[k] = wb_dest_preg_q[WB_LD_BASE + k];
    assign fw_fres[k] = {ld_box_w_q[k] ? 32'hFFFF_FFFF : wb_result_q[WB_LD_BASE + k][XLEN_BITS-1:32],
                         ld_box_h_q[k] ? 16'hFFFF      : wb_result_q[WB_LD_BASE + k][31:16],
                         wb_result_q[WB_LD_BASE + k][15:0]};
  end
  logic [NU-1:0] u_left [NC+1];
  assign u_left[0] = u_w;
  for (genvar j = 0; j < NC; j++) begin : g_cw
    logic [NU-1:0] sel;
    ttg_first_set #(.N(NU)) u_pick (.req(u_left[j]), .onehot(sel), .any(fw_wen[NLD + j]));
    assign u_left[j+1] = u_left[j] & ~sel;
    ttg_onehot_mux #(.N(NU), .W(PRF_IDX_WIDTH)) u_md (.sel(sel), .data(u_dest), .out(fw_dest[NLD + j]));
    ttg_onehot_mux #(.N(NU), .W(FW)) u_mf (.sel(sel), .data(u_fres_val), .out(fw_fres[NLD + j]));
  end
  logic unused_u_left;
  assign unused_u_left = |u_left[NC];

  // ---- EXP-121 4-Bank x 2W/bank shared FP write compaction (filter INT loads out first!) ----
  localparam int FP_W        = $clog2(FPRF_NUM);
  localparam int FP_WR_BK_W  = $clog2(FPRF_WR_BANK_NUM);
  localparam int FP_WR_ROW_W = FP_W - FP_WR_BK_W;
  localparam int FP_WR_TOT   = FPRF_WR_BANK_NUM * FPRF_WR_BANK_PORTS;

  logic [FPL-1:0]         fw_fp_wen;
  logic [FP_WR_ROW_W-1:0] fw_fp_row [FPL];
  for (genvar k = 0; k < FPL; k++) begin : g_fw_fp
    assign fw_fp_wen[k] = fw_wen[k] && (fw_dest[k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                          (fw_dest[k] < PRF_IDX_WIDTH'(TAG_NUM));
    assign fw_fp_row[k] = fw_dest[k][FP_WR_BK_W +: FP_WR_ROW_W];
  end

  logic [FP_WR_TOT-1:0]   fp_wr_wen;
  logic [FP_WR_ROW_W-1:0] fp_wr_row  [FP_WR_TOT];
  logic [FW-1:0]          fp_wr_data [FP_WR_TOT];
  for (genvar b = 0; b < FPRF_WR_BANK_NUM; b++) begin : g_fp_wb_bank
    logic [FPL-1:0] bank_req;
    logic [FPL-1:0] pick_oh [FPRF_WR_BANK_PORTS];
    logic [FPRF_WR_BANK_PORTS-1:0] pick_v;
    for (genvar k = 0; k < FPL; k++) begin : g_breq
      assign bank_req[k] = fw_fp_wen[k] && (fw_dest[k][FP_WR_BK_W-1:0] == FP_WR_BK_W'(b));
    end
    ttg_pick_k #(.N(FPL), .K(FPRF_WR_BANK_PORTS)) u_wb_pick (
      .req     (bank_req),
      .pick_oh (pick_oh),
      .valid   (pick_v)
    );
    for (genvar j = 0; j < FPRF_WR_BANK_PORTS; j++) begin : g_wport
      localparam int BK = b * FPRF_WR_BANK_PORTS + j;
      assign fp_wr_wen[BK] = pick_v[j];
      ttg_onehot_mux #(.N(FPL), .W(FP_WR_ROW_W)) u_wrow  (.sel(pick_oh[j]), .data(fw_fp_row), .out(fp_wr_row[BK]));
      ttg_onehot_mux #(.N(FPL), .W(FW))          u_wdata (.sel(pick_oh[j]), .data(fw_fres),   .out(fp_wr_data[BK]));
    end
`ifndef SYNTHESIS
    always_ff @(posedge clk) if (rst_n) begin
      assert ($countones(bank_req) <= FPRF_WR_BANK_PORTS)
        else $error("[prf] EXP-121 FP write bank %0d overflow: %0d writes > %0d (bank_req=%b)",
                    b, $countones(bank_req), FPRF_WR_BANK_PORTS, bank_req);
    end
`endif
  end

  // ---- RR-stage 10R -> 2B x 4R FP PRF bank arbitration (pure-FF fp_byp_mask_q at t=0, zero CAM) ----
  localparam int FP_WB_D_N  = 9;
  localparam int FP_BYP_D_N = FP_WB_D_N + 1;  // 9 FP-capable WB lanes + 1 next-cycle FDIV bypass
  localparam int FP_RD_TOT  = FPRF_RD_BANK_NUM * FPRF_RD_BANK_PORTS;
  localparam int FP_RD_LO_N = 8;
  localparam int FP_RD_HI_N = ((FPRF_NUM / FPRF_RD_BANK_NUM) + FP_RD_LO_N - 1) / FP_RD_LO_N;
  localparam int BM_LO_W    = 4;
  localparam int BM_LO_N    = 1 << BM_LO_W;
  localparam int BM_HI_W    = FP_W - BM_LO_W;
  localparam int BM_HI_N    = (FPRF_NUM + BM_LO_N - 1) / BM_LO_N;  // 160 / 16 = 10
  localparam int FP_WB_WL [FP_WB_D_N] = '{
    WB_ALU_BASE + 2, WB_ALU_BASE + 3,
    WB_FP_BASE + 0, WB_FP_BASE + 1, WB_FP_BASE + 2,
    WB_LD_BASE + 0, WB_LD_BASE + 1, WB_LD_BASE + 2, WB_LD_BASE + 3
  };

  // Pre-decode next-cycle FP WB + FDIV bypass tags into a 160-bit pure-FF bitmap (16 x 10 factored decode).
  // Eliminates 100x 8-bit RR comparators (~100 ps off FP RR / STD FP / prf2iss_rf_cancel[15:11]).
  logic [FP_BYP_D_N-1:0]            fp_byp_d_en;
  logic [FP_W-1:0]                  fp_byp_d_preg [FP_BYP_D_N];
  logic [BM_LO_N-1:0]               fp_byp_dec_lo [FP_BYP_D_N];
  logic [BM_HI_N-1:0]               fp_byp_dec_hi [FP_BYP_D_N];
  logic [FPRF_NUM-1:0]              fp_byp_mask_d, fp_byp_mask_q;

  for (genvar k = 0; k < FP_WB_D_N; k++) begin : g_fp_byp_wb
    localparam int L = FP_WB_WL[k];
    logic wb_killed;
    assign wb_killed        = dec_bcast_mispred &&
                              ttg_rob_younger(exe2prf[L].rob_idx, exe2prf[L].rob_flag,
                                              dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag);
    assign fp_byp_d_en[k]   = !rob_bcast_flush && exe2prf[L].valid && exe2prf[L].dest_en && !wb_killed &&
                              exe2prf[L].dest_preg[PRF_IDX_WIDTH-1];
    assign fp_byp_d_preg[k] = exe2prf[L].dest_preg[FP_W-1:0];
  end
  assign fp_byp_d_en[FP_WB_D_N]   = !rob_bcast_flush && exu2prf_fdiv_byp_next_v;
  assign fp_byp_d_preg[FP_WB_D_N] = exu2prf_fdiv_byp_next_preg[FP_W-1:0];

  for (genvar k = 0; k < FP_BYP_D_N; k++) begin : g_fp_byp_dec
    for (genvar d = 0; d < BM_LO_N; d++) begin : g_lo
      assign fp_byp_dec_lo[k][d] = (fp_byp_d_preg[k][BM_LO_W-1:0] == BM_LO_W'(d));
    end
    for (genvar h = 0; h < BM_HI_N; h++) begin : g_hi
      assign fp_byp_dec_hi[k][h] = fp_byp_d_en[k] && (fp_byp_d_preg[k][BM_LO_W +: BM_HI_W] == BM_HI_W'(h));
    end
  end
  for (genvar p = 0; p < FPRF_NUM; p++) begin : g_fp_bmask
    localparam int P_LO = p & (BM_LO_N - 1);
    localparam int P_HI = p >> BM_LO_W;
    logic [FP_BYP_D_N-1:0] p_hits;
    for (genvar k = 0; k < FP_BYP_D_N; k++) begin : g_pk
      assign p_hits[k] = fp_byp_dec_hi[k][P_HI] & fp_byp_dec_lo[k][P_LO];
    end
    assign fp_byp_mask_d[p] = |p_hits;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) fp_byp_mask_q <= '0;
    else        fp_byp_mask_q <= fp_byp_mask_d;
  end

  logic [NRD-1:0]                  fp_raw_v, fp_lsubyp, fp_base_valid, fp_rf_req_valid;
  logic [FP_W-1:0]                 fp_rd_preg_lo [NRD];
  logic [FP_RD_TOT*FP_RD_LO_N-1:0] fp_bank_rd_lo;
  logic [FP_RD_TOT*FP_RD_HI_N-1:0] fp_bank_rd_hi;
  logic [FP_RD_TOT-1:0]            fp_rd_sel [NRD];
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: fp_req_ok[3:0] are const 1 (K=4)
  logic [NRD-1:0]                  fp_req_ok;
  /* verilator lint_on UNUSEDSIGNAL */

  assign fp_raw_v[0]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v[1]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v[2]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
  assign fp_raw_v[3]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v[4]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v[5]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
  assign fp_raw_v[6]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 2];
  assign fp_raw_v[7]  = iss2prf_raw_valid[IQ_FP_PORT_BASE + 2];
  assign fp_raw_v[8]  = iss2prf_raw_valid[IQ_STD_PORT_BASE + 0];
  assign fp_raw_v[9]  = iss2prf_raw_valid[IQ_STD_PORT_BASE + 1];

  assign fp_lsubyp[0] = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsubyp[1] = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsubyp[2] = iss2prf_src3_lsubyp[IQ_FP_PORT_BASE + 0];
  assign fp_lsubyp[3] = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsubyp[4] = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsubyp[5] = iss2prf_src3_lsubyp[IQ_FP_PORT_BASE + 1];
  assign fp_lsubyp[6] = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 2];
  assign fp_lsubyp[7] = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 2];
  assign fp_lsubyp[8] = iss2prf_src2_lsubyp[IQ_STD_PORT_BASE + 0];
  assign fp_lsubyp[9] = iss2prf_src2_lsubyp[IQ_STD_PORT_BASE + 1];

  for (genvar r = 0; r < NRD; r++) begin : g_fp_req
    logic in_fp_r;
    assign fp_rd_preg_lo[r] = fp_rd_preg[r][FP_W-1:0];
    assign in_fp_r          = (fp_rd_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                              (fp_rd_preg[r] < PRF_IDX_WIDTH'(TAG_NUM));
    assign fp_base_valid[r] = fp_raw_v[r] && fp_rd_en[r] && in_fp_r && !fp_lsubyp[r];
    if ((FPRF_NUM == 160) && (BM_LO_W == 4) && (BM_HI_N == 10)) begin : g_bm_bal
      // Balanced inverting 4x4x10 one-hot lookup into 160-bit pure-FF fp_byp_mask_q
      logic [3:0] d0_oh, d1_oh;
      logic [9:0] hi_oh;
      logic [9:0] q16;
      logic [4:0] k_n;
      logic       a0, a1;
      for (genvar j = 0; j < 4; j++) begin : g_d01
        assign d0_oh[j] = (fp_rd_preg_lo[r][1:0] == 2'(j));
        assign d1_oh[j] = (fp_rd_preg_lo[r][3:2] == 2'(j));
      end
      for (genvar h = 0; h < 10; h++) begin : g_hi
        logic [3:0] q4;
        logic       h0_n, h1_n;
        assign hi_oh[h] = (fp_rd_preg_lo[r][7:4] == 4'(h));
        for (genvar g = 0; g < 4; g++) begin : g_q4
          localparam int BASE = h * 16 + g * 4;
          logic g0_n, g1_n;
          assign g0_n  = ~((fp_byp_mask_q[BASE + 0] & d0_oh[0]) | (fp_byp_mask_q[BASE + 1] & d0_oh[1]));
          assign g1_n  = ~((fp_byp_mask_q[BASE + 2] & d0_oh[2]) | (fp_byp_mask_q[BASE + 3] & d0_oh[3]));
          assign q4[g] = ~(g0_n & g1_n);
        end
        assign h0_n   = ~((q4[0] & d1_oh[0]) | (q4[1] & d1_oh[1]));
        assign h1_n   = ~((q4[2] & d1_oh[2]) | (q4[3] & d1_oh[3]));
        assign q16[h] = ~(h0_n & h1_n);
      end
      for (genvar p = 0; p < 5; p++) begin : g_k5
        assign k_n[p] = ~((q16[2*p] & hi_oh[2*p]) | (q16[2*p + 1] & hi_oh[2*p + 1]));
      end
      assign a0                 = ~(k_n[0] & k_n[1] & k_n[2]);
      assign a1                 = ~(k_n[3] & k_n[4] & fp_base_valid[r]);
      assign fp_rf_req_valid[r] = ~(a0 | a1);
    end else begin : g_bm_gen
      logic [BM_HI_N-1:0]      bmask_row;
      logic [(1<<BM_HI_W)-1:0] bmask_row_pad;
      logic                    fp_byp_hit_r;
      for (genvar h = 0; h < BM_HI_N; h++) begin : g_bmh
        logic [BM_LO_N-1:0] row_slice;
        assign row_slice    = fp_byp_mask_q[h * BM_LO_N +: BM_LO_N];
        assign bmask_row[h] = row_slice[fp_rd_preg_lo[r][BM_LO_W-1:0]];
      end
      assign bmask_row_pad      = {{((1 << BM_HI_W) - BM_HI_N){1'b0}}, bmask_row};
      assign fp_byp_hit_r       = bmask_row_pad[fp_rd_preg_lo[r][BM_LO_W +: BM_HI_W]];
      assign fp_rf_req_valid[r] = fp_base_valid[r] && !fp_byp_hit_r;
    end
  end

  prf_fp_bank_arb #(
    .NREQ  (NRD),
    .NBANK (FPRF_RD_BANK_NUM),
    .K     (FPRF_RD_BANK_PORTS),
    .FP_N  (FPRF_NUM)
  ) u_fp_bank_arb (
    .req_valid     (fp_rf_req_valid),
    .dup_req_valid (fp_base_valid),
    .req_preg      (fp_rd_preg_lo),
    .bank_rd_lo    (fp_bank_rd_lo),
    .bank_rd_hi    (fp_bank_rd_hi),
    .rd_sel        (fp_rd_sel),
    .req_ok        (fp_req_ok)
  );

  assign fp_rf_cancel[IQ_STD_PORT_BASE + 0] = !fp_req_ok[8];
  assign fp_rf_cancel[IQ_STD_PORT_BASE + 1] = !fp_req_ok[9];
  assign fp_rf_cancel[IQ_FP_PORT_BASE + 0]  = 1'b0;  // K=4 >= 3: FP0 (r=0..2) never cancels
  assign fp_rf_cancel[IQ_FP_PORT_BASE + 1]  = !fp_req_ok[4] || !fp_req_ok[5];
  assign fp_rf_cancel[IQ_FP_PORT_BASE + 2]  = !fp_req_ok[6] || !fp_req_ok[7];

`ifndef SYNTHESIS
  // EXP-121 FP PRF invariants: Port 15 no fsrc3, FP0 never cancels, <=2 FPU / <=4 LD FP writes,
  // independent RR fp_rf_req_valid & iss2prf_fdiv_byp equivalence oracles against live RR/EX state.
  function automatic logic fp_fdiv_byp_oracle();
    return exe2prf[FDIV_LANE].valid && exe2prf[FDIV_LANE].dest_en &&
           (exe2prf[FDIV_LANE].op == dis_pkg::UOP_FDIV) &&
           (exe2prf[FDIV_LANE].dest_preg >= PRF_IDX_WIDTH'(FP_TAG_BASE));
  endfunction

  function automatic logic [NRD-1:0] fp_rf_req_oracle();
    logic [NRD-1:0]           ref_raw_v, ref_rd_en, ref_lsubyp, req_ref;
    logic [PRF_IDX_WIDTH-1:0] ref_rd_preg [NRD];
    logic                     fdiv_v;
    ref_raw_v[0]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
    ref_raw_v[1]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
    ref_raw_v[2]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 0];
    ref_raw_v[3]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
    ref_raw_v[4]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
    ref_raw_v[5]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 1];
    ref_raw_v[6]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 2];
    ref_raw_v[7]   = iss2prf_raw_valid[IQ_FP_PORT_BASE + 2];
    ref_raw_v[8]   = iss2prf_raw_valid[IQ_STD_PORT_BASE + 0];
    ref_raw_v[9]   = iss2prf_raw_valid[IQ_STD_PORT_BASE + 1];
    ref_rd_en[0]   = iss2prf_uop[IQ_FP_PORT_BASE + 0].src1_en && iss2prf_uop[IQ_FP_PORT_BASE + 0].src1_fp;
    ref_rd_en[1]   = iss2prf_uop[IQ_FP_PORT_BASE + 0].src2_en && iss2prf_uop[IQ_FP_PORT_BASE + 0].src2_fp;
    ref_rd_en[2]   = iss2prf_uop[IQ_FP_PORT_BASE + 0].src3_en;
    ref_rd_en[3]   = iss2prf_uop[IQ_FP_PORT_BASE + 1].src1_en && iss2prf_uop[IQ_FP_PORT_BASE + 1].src1_fp;
    ref_rd_en[4]   = iss2prf_uop[IQ_FP_PORT_BASE + 1].src2_en && iss2prf_uop[IQ_FP_PORT_BASE + 1].src2_fp;
    ref_rd_en[5]   = iss2prf_uop[IQ_FP_PORT_BASE + 1].src3_en;
    ref_rd_en[6]   = iss2prf_uop[IQ_FP_PORT_BASE + 2].src1_en && iss2prf_uop[IQ_FP_PORT_BASE + 2].src1_fp;
    ref_rd_en[7]   = iss2prf_uop[IQ_FP_PORT_BASE + 2].src2_en && iss2prf_uop[IQ_FP_PORT_BASE + 2].src2_fp;
    ref_rd_en[8]   = iss2prf_uop[IQ_STD_PORT_BASE + 0].src2_en && iss2prf_uop[IQ_STD_PORT_BASE + 0].src2_fp;
    ref_rd_en[9]   = iss2prf_uop[IQ_STD_PORT_BASE + 1].src2_en && iss2prf_uop[IQ_STD_PORT_BASE + 1].src2_fp;
    ref_rd_preg[0] = iss2prf_uop[IQ_FP_PORT_BASE + 0].src1_preg;
    ref_rd_preg[1] = iss2prf_uop[IQ_FP_PORT_BASE + 0].src2_preg;
    ref_rd_preg[2] = iss2prf_uop[IQ_FP_PORT_BASE + 0].src3_preg;
    ref_rd_preg[3] = iss2prf_uop[IQ_FP_PORT_BASE + 1].src1_preg;
    ref_rd_preg[4] = iss2prf_uop[IQ_FP_PORT_BASE + 1].src2_preg;
    ref_rd_preg[5] = iss2prf_uop[IQ_FP_PORT_BASE + 1].src3_preg;
    ref_rd_preg[6] = iss2prf_uop[IQ_FP_PORT_BASE + 2].src1_preg;
    ref_rd_preg[7] = iss2prf_uop[IQ_FP_PORT_BASE + 2].src2_preg;
    ref_rd_preg[8] = iss2prf_uop[IQ_STD_PORT_BASE + 0].src2_preg;
    ref_rd_preg[9] = iss2prf_uop[IQ_STD_PORT_BASE + 1].src2_preg;
    ref_lsubyp[0]  = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 0];
    ref_lsubyp[1]  = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 0];
    ref_lsubyp[2]  = iss2prf_src3_lsubyp[IQ_FP_PORT_BASE + 0];
    ref_lsubyp[3]  = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 1];
    ref_lsubyp[4]  = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 1];
    ref_lsubyp[5]  = iss2prf_src3_lsubyp[IQ_FP_PORT_BASE + 1];
    ref_lsubyp[6]  = iss2prf_src1_lsubyp[IQ_FP_PORT_BASE + 2];
    ref_lsubyp[7]  = iss2prf_src2_lsubyp[IQ_FP_PORT_BASE + 2];
    ref_lsubyp[8]  = iss2prf_src2_lsubyp[IQ_STD_PORT_BASE + 0];
    ref_lsubyp[9]  = iss2prf_src2_lsubyp[IQ_STD_PORT_BASE + 1];
    fdiv_v         = fp_fdiv_byp_oracle();
    for (int r = 0; r < NRD; r++) begin
      logic wb_hit_r, fdiv_hit_r, in_fp_r;
      in_fp_r    = (ref_rd_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) && (ref_rd_preg[r] < PRF_IDX_WIDTH'(TAG_NUM));
      wb_hit_r   = 1'b0;
      for (int k = 0; k < FPL; k++) begin
        if (fw_fp_wen[k] && (fw_dest[k] == ref_rd_preg[r])) wb_hit_r = 1'b1;
      end
      fdiv_hit_r = fdiv_v && (exe2prf[FDIV_LANE].dest_preg == ref_rd_preg[r]);
      req_ref[r] = ref_raw_v[r] && ref_rd_en[r] && in_fp_r && !wb_hit_r && !ref_lsubyp[r] && !fdiv_hit_r;
    end
    return req_ref;
  endfunction

  logic            fdiv_byp_v_chk_q;
  logic [FP_W-1:0] fdiv_byp_p_chk_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fdiv_byp_v_chk_q <= 1'b0;
      fdiv_byp_p_chk_q <= '0;
    end else begin
      fdiv_byp_v_chk_q <= !rob_bcast_flush && exu2prf_fdiv_byp_next_v;
      fdiv_byp_p_chk_q <= exu2prf_fdiv_byp_next_preg[FP_W-1:0];
    end
  end

  function automatic logic [FPRF_NUM-1:0] fp_byp_mask_oracle();
    logic [FPRF_NUM-1:0] m;
    logic                fdiv_v;
    m      = '0;
    fdiv_v = fp_fdiv_byp_oracle();
    for (int k = 0; k < FPL; k++) begin
      if (fw_fp_wen[k]) m[fw_dest[k][FP_W-1:0]] = 1'b1;
    end
    if (fdiv_v && (exe2prf[FDIV_LANE].dest_preg < PRF_IDX_WIDTH'(TAG_NUM)))
      m[exe2prf[FDIV_LANE].dest_preg[FP_W-1:0]] = 1'b1;
    return m;
  endfunction

  always_ff @(posedge clk) if (rst_n) begin : g_fp_sva_chk
    assert (!(iss2prf_raw_valid[IQ_FP_PORT_BASE + 2] && iss2prf_uop[IQ_FP_PORT_BASE + 2].src3_en))
      else $error("[prf] Port 15 (FP2 = FDIV|FMISC) asserted src3_en!");
    assert (!fp_rf_cancel[IQ_FP_PORT_BASE])
      else $error("[prf] FP0 (Port 13) must never fail 2B x 4R bank arb!");
    assert (fpu_writes <= FPRF_FPU_WR_PORTS)
      else $error("[prf] fpu_writes=%0d > FPRF_FPU_WR_PORTS=%0d", fpu_writes, FPRF_FPU_WR_PORTS);
    assert ($countones(fw_fp_wen[NLD-1:0]) <= LSU_LOAD_WB_WIDTH)
      else $error("[prf] ld_fp_writes > LSU_LOAD_WB_WIDTH");
    for (int l = 0; l < WB_LD_BASE; l++) begin
      if (!wl_fpu(l)) begin
        assert (!(wb_wen_q[l] && (wb_dest_preg_q[l] >= PRF_IDX_WIDTH'(FP_TAG_BASE))))
          else $error("[prf] non-FP ALU lane %0d wrote FP preg %0d", l, wb_dest_preg_q[l]);
      end
    end
    if (!rob_bcast_flush) begin
      assert (fdiv_byp_v_chk_q == fp_fdiv_byp_oracle())
        else $error("[prf] fdiv_byp_v_chk_q=%0b != live exe2prf[FDIV_LANE] ref=%0b",
                    fdiv_byp_v_chk_q, fp_fdiv_byp_oracle());
      if (fp_fdiv_byp_oracle()) begin
        assert (fdiv_byp_p_chk_q == exe2prf[FDIV_LANE].dest_preg[FP_W-1:0])
          else $error("[prf] fdiv_byp_p_chk_q=%0d != live exe2prf[FDIV_LANE] preg=%0d",
                      fdiv_byp_p_chk_q, exe2prf[FDIV_LANE].dest_preg[FP_W-1:0]);
      end
      assert (fp_byp_mask_q == fp_byp_mask_oracle())
        else $error("[prf] fp_byp_mask_q=%h != live oracle=%h", fp_byp_mask_q, fp_byp_mask_oracle());
    end
    for (int r = 0; r < NRD; r++) begin
      assert ($onehot0(fp_rd_sel[r]))
        else $error("[prf] non-onehot0 fp_rd_sel[%0d]=%b", r, fp_rd_sel[r]);
      if (!rob_bcast_flush) begin
        assert (fp_rf_req_valid[r] == fp_rf_req_oracle()[r])
          else $error("[prf] EXP-121 RR fp_rf_req_valid[%0d]=%0b != RR ref=%0b (preg=%0d)",
                      r, fp_rf_req_valid[r], fp_rf_req_oracle()[r], fp_rd_preg[r]);
      end
    end
  end
`endif

  prf_fp #(
    .NRD      (NRD),
    .RD_NBANK (FPRF_RD_BANK_NUM),
    .RD_K     (FPRF_RD_BANK_PORTS),
    .WR_NBANK (FPRF_WR_BANK_NUM),
    .WR_K     (FPRF_WR_BANK_PORTS),
    .BYP_NUM  (FP_BYP_N)
  ) u_fp (
    .clk, .rst_n,
    .wr_wen        (fp_wr_wen),
    .wr_row        (fp_wr_row),
    .wr_data       (fp_wr_data),
    .bank_rd_lo    (fp_bank_rd_lo),
    .bank_rd_hi    (fp_bank_rd_hi),
    .rd_sel        (fp_rd_sel),
    .byp_wen       (fp_byp_wen),
    .byp_dest_preg (fp_byp_preg),
    .byp_fresult   (fp_byp_fres),
    .rd_en         (fp_rd_en),
    .rd_preg       (fp_rd_preg),
    .rd_data       (fp_rd_data)
  );

  // ---- FTQ PC read: BRU + PC-ALU lanes (Port 4, Port 5) -> FTQ_PRF_PC_PORT_NUM (= 2) ports; the FTQ reads every
  // port every cycle (no request valid), a lane uses the answer only when its uop needs the PC ----
  for (genvar p = 0; p < FTQ_PRF_PC_PORT_NUM; p++) begin : g_port
    localparam int LANE = IQ_BR_PORT_BASE + p;
    assign ftq_prf_pc_req_ftq_idx[p]    = iss2prf_uop[LANE].ftq_idx;
    assign ftq_prf_pc_req_ftq_offset[p] = iss2prf_uop[LANE].ftq_offset;
    assign lane_pc[LANE]                = ftq_prf_pc_resp_pc[p];
    assign lane_pred_taken[LANE]        = ftq_prf_pc_resp_pred_taken[p];
    assign lane_is_rvc[LANE]            = ftq_prf_pc_resp_is_rvc[p];
    assign lane_next_pc[LANE]           = ftq_prf_pc_resp_next_pc[p];
  end
  for (genvar i = 0; i < NIP; i++) begin : g_nopc
    if (!(i >= IQ_BR_PORT_BASE && i < IQ_BR_PORT_BASE + BRU_NUM)) begin : g_tie
      assign lane_pc[i]         = '0;
      assign lane_pred_taken[i] = 1'b0;
      assign lane_is_rvc[i]     = 1'b0;
      assign lane_next_pc[i]    = '0;
    end
  end

  // ---- load wake-up (fixed LSU_LOAD_WB_WIDTH load lanes at WB_LD_BASE) ----
  logic [LSU_LOAD_WB_WIDTH-1:0] ld_wb_wen, ld_wb_is_load, ld_wb_rob_flag;
  logic [PRF_IDX_WIDTH-1:0]     ld_wb_dest_preg [LSU_LOAD_WB_WIDTH];
  logic [ROB_IDX_WIDTH-1:0]     ld_wb_rob_idx   [LSU_LOAD_WB_WIDTH];
  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_ld_awake
    assign ld_wb_wen[k]       = wb_wen_q[WB_LD_BASE + k];
    assign ld_wb_is_load[k]   = wb_is_load_q[WB_LD_BASE + k];
    assign ld_wb_dest_preg[k] = wb_dest_preg_q[WB_LD_BASE + k];
    assign ld_wb_rob_idx[k]   = wb_rob_idx_q[WB_LD_BASE + k];
    assign ld_wb_rob_flag[k]  = wb_rob_flag_q[WB_LD_BASE + k];
  end
  prf_awake #(.WAKE_NUM(LSU_LOAD_WB_WIDTH)) u_awake (
    .wb_wen         (ld_wb_wen),
    .wb_is_load     (ld_wb_is_load),
    .wb_dest_preg   (ld_wb_dest_preg),
    .wb_rob_idx     (ld_wb_rob_idx),
    .wb_rob_flag    (ld_wb_rob_flag),
    .bcast_mispred  (dec_bcast_mispred),
    .bcast_rob_idx  (dec_bcast_redirect_rob_idx),
    .bcast_rob_flag (dec_bcast_redirect_rob_flag),
    .wake_valid     (prf_awake_wake_valid),
    .wake_preg      (prf_awake_wake_preg)
  );
`ifndef SYNTHESIS
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int l = 0; l < WL; l++) begin
        if ((l < WB_LD_BASE) || (l >= WB_LD_BASE + LSU_LOAD_WB_WIDTH)) begin
          assert (!(wb_wen_q[l] && wb_is_load_q[l]))
            else $error("[prf] non-LD lane %0d asserted wb_is_load_q", l);
        end
      end
    end
  end
`endif

endmodule

`default_nettype wire
