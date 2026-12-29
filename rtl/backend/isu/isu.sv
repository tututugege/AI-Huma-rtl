// Ref: back-end/Isu.cpp  class Isu  (comb_begin/ready/awake/calc_latency_next/enq/issue/flush/seq)
`default_nettype none

// Issue unit: issue queues (INT0, INT1, MEM, STD, BR, FP) plus the wake-up network.
// Top level adapts packed dis2iss / iss2prf structs to isu_iq, isu_wake_src and isu_wake_bus.
module isu
  import ttg_cfg_pkg::*;
  import isu_pkg::*, ttg_util_pkg::ttg_rob_younger;
  import dis_pkg::dis_iss_uop_t, dis_pkg::DIS_ISS_UOP_W;
(
  input  logic                                         clk,
  input  logic                                         rst_n,
  // dispatch -> issue queues (Isu::comb_enq): 7 physical IQs x 4 active enqueue lanes = 28 ports
  input  logic [IQ_NUM*IQ_DISPATCH_WIDTH-1:0]               dis2iss_req_valid,
  input  logic [IQ_NUM*IQ_DISPATCH_WIDTH*DIS_ISS_UOP_W-1:0] dis2iss_req_uop,
  // wake-ups driven by the LSU ([0..LDU-1] L1 spec, [LDU..2*LDU-1] L3, [2*LDU..3*LDU-1] L2b/L2a, [3*LDU..] WBP)
  input  logic [3*LSU_LDU_COUNT+1:0] lsu2iss_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]   lsu2iss_wake_preg [3*LSU_LDU_COUNT+2],
  input  logic [LSU_LDU_COUNT-1:0]   lsu2iss_l2spec_mask,
  input  logic [LSU_LDU_COUNT-1:0]   lsu2iss_cancel_valid,
  input  logic [PRF_IDX_WIDTH-1:0]   lsu2iss_cancel_preg [LSU_LDU_COUNT],
  input  logic [LSU_RQ_IDX_WIDTH:0]  lsu2iss_rq_active,
  // load write-back wake-ups, DIV write-back notice, broadcasts
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_awake_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]     prf_awake_wake_preg [LSU_LOAD_WB_WIDTH],
  input  logic [ISSUE_WIDTH-1:0]       prf2iss_rf_cancel,
  input  logic                         exe2iss_div_wb_in2,
  input  logic                         exe2iss_div_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]     exe2iss_div_wake_preg,
  input  logic [3:0]                   exe2iss_inflight_loads,
  input  logic                         rob_bcast_flush,
  input  logic                         rob_bcast_head_incomplete_valid,
  input  logic [ROB_IDX_WIDTH-1:0]     rob_bcast_head_incomplete_rob_idx,
  input  logic                         dec_bcast_mispred,
  input  logic [ROB_IDX_WIDTH-1:0]     dec_bcast_redirect_rob_idx,
  input  logic                         dec_bcast_redirect_rob_flag,
  // outputs
  output logic [READY_NUM_W-1:0]       iss2dis_ready_num [IQ_NUM],
  output logic [ISSUE_WIDTH-1:0]       iss2prf_valid,
  output isu_uop_t                     iss2prf_uop       [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]           iss2prf_src1_byp    [ISSUE_WIDTH],
  output logic [ALU_NUM-1:0]           iss2prf_src2_byp    [ISSUE_WIDTH],
  output logic [ISSUE_WIDTH-1:0]       iss2prf_src1_lsubyp,
  output logic [ISSUE_WIDTH-1:0]       iss2prf_src2_lsubyp,
  output logic [ISSUE_WIDTH-1:0]       iss2prf_src3_lsubyp,
  output logic [ISSUE_WIDTH-1:0]       iss2prf_src1_wbbyp,
  output logic [ISSUE_WIDTH-1:0]       iss2prf_src2_wbbyp,
  output logic [LSU_LDU_COUNT-1:0]     iss2prf_spec_mask   [ISSUE_WIDTH],
  output logic [WAKE_NUM-1:0]          iss_awake_wake_valid,
  output logic [PRF_IDX_WIDTH-1:0]     iss_awake_wake_preg [WAKE_NUM],
  output logic [ALU_NUM-1:0]           iss_awake_cancel_valid,
  output logic [PRF_IDX_WIDTH-1:0]     iss_awake_cancel_preg [ALU_NUM]
);

`ifndef SYNTHESIS
  if (IQ_AGU_PORT_BASE != 6 || WAKE_PORTS != ALU_NUM || FAST_WAKE_BASE + FAST_UNITS + FPW_CH != WAKE_NUM ||
      IQ_DISPATCH_WIDTH != 4 || LSU_AGU_COUNT != 5 || LSU_AGU_SHARED != 2) begin : g_cfg_check
    $error("isu: config.h layout changed, isu_pkg port tables need updating");
  end
`endif

  localparam int CANCEL_N = LSU_LDU_COUNT;

  logic                       flush_br;
  logic                       issue_block;
  logic [ISSUE_WIDTH-1:0]     grant_valid;
  isu_uop_t [ISSUE_WIDTH-1:0] grant_uop;
  logic [ISSUE_WIDTH-1:0]     cand_valid_all;
  logic [ALU_NUM-1:0]         grant_src1_byp      [ISSUE_WIDTH];
  logic [ALU_NUM-1:0]         grant_src2_byp      [ISSUE_WIDTH];
  logic [ISSUE_WIDTH-1:0]     grant_src1_lsubyp_all, grant_src2_lsubyp_all, grant_src3_lsubyp_all, grant_rf_park_all;
  logic [ISSUE_WIDTH-1:0]     grant_src1_wbbyp_all, grant_src2_wbbyp_all;
  logic [LSU_LDU_COUNT-1:0]   grant_spec_mask_all [ISSUE_WIDTH];
  logic [WAKE_NUM-1:0]        wake_valid;
  logic [PRF_IDX_WIDTH-1:0]   wake_preg [WAKE_NUM];
  logic [ALU_NUM-1:0]         fast_cancel_raw, fast_cancel_valid;
  logic [PRF_IDX_WIDTH-1:0]   fast_cancel_preg [ALU_NUM];
  logic [LSU_LDU_COUNT-1:0]   lsu_l1_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]   lsu_l1_wake_preg [LSU_LDU_COUNT];
  logic [LSU_LDU_COUNT-1:0]   lsu_l2_wake_valid;
  logic [PRF_IDX_WIDTH-1:0]   lsu_l2_wake_preg [LSU_LDU_COUNT];
  logic [LSU_LDU_COUNT-1:0]   lsu_l1_prev_valid_q;
  logic [PRF_IDX_WIDTH-1:0]   lsu_l1_prev_preg_q [LSU_LDU_COUNT];
  logic [FAST_UNITS-1:0]      fast_wake_valid;
  logic [$clog2(PRF_NUM)-1:0] fast_wake_preg     [FAST_UNITS];
  logic [FAST_UNITS-1:0]      fast_prev_valid_q;
  logic [$clog2(PRF_NUM)-1:0] fast_prev_preg_q   [FAST_UNITS];
  logic [MUL_UNITS-1:0]       mul_prev_valid_q;
  logic [PRF_IDX_WIDTH-1:0]   mul_prev_preg_q    [MUL_UNITS];
  logic [ALU_NUM-1:0]         slow_exu_valid;
  logic [$clog2(PRF_NUM)-1:0] slow_exu_preg [ALU_NUM];
  logic [PRF_NUM-1:0]         woken_det_int;
  logic [FPRF_NUM-1:0]        woken_det_fp;

  // Split IQ_MEM ReplayQueue[LSU_RQ_SIZE] admission credit flow:
  //   Pre-select static per-bank split purely from registered demand + 1-bit ld_bgt_tog_q
  //   (clears to 0 on rob_bcast_flush matching Isu::clear_wake_state; ZERO cross-bank wire after select).
  logic                      ld_bgt_tog_q, ld_bgt_tog_d;
  logic [LSU_RQ_IDX_WIDTH:0] rq_demand;
  logic [2:0]                mem_ld_budget;
  logic [1:0]                mem_ld0_budget, mem_ld1_budget;
  logic                      mem_ld_head_bypass;
  always_comb begin
    logic [LSU_RQ_IDX_WIDTH:0] rem;
    logic [1:0]                hi_bgt, lo_bgt;
    rem = '0;
    rq_demand = lsu2iss_rq_active + (LSU_RQ_IDX_WIDTH+1)'(exe2iss_inflight_loads);
    if (rq_demand >= (LSU_RQ_IDX_WIDTH+1)'(LSU_RQ_SIZE - 1)) begin
      mem_ld_budget = 3'd0;
    end else begin
      rem = (LSU_RQ_IDX_WIDTH+1)'(LSU_RQ_SIZE - 1) - rq_demand;
      mem_ld_budget = (rem >= (LSU_RQ_IDX_WIDTH+1)'(LSU_LDU_COUNT)) ? 3'(LSU_LDU_COUNT) : rem[2:0];
    end
    hi_bgt             = mem_ld_budget[2:1] + {1'b0, mem_ld_budget[0]};
    lo_bgt             = mem_ld_budget[2:1];
    mem_ld0_budget     = ld_bgt_tog_q ? lo_bgt : hi_bgt;
    mem_ld1_budget     = ld_bgt_tog_q ? hi_bgt : lo_bgt;
    mem_ld_head_bypass = (mem_ld_budget == 3'd0) &&
                         (rq_demand < (LSU_RQ_IDX_WIDTH+1)'(LSU_RQ_SIZE)) &&
                         rob_bcast_head_incomplete_valid;
    ld_bgt_tog_d       = rob_bcast_flush ? 1'b0 : ~ld_bgt_tog_q;
  end
  always_ff @(posedge clk) begin
    if (!rst_n) ld_bgt_tog_q <= 1'b0;
    else        ld_bgt_tog_q <= ld_bgt_tog_d;
  end

  assign flush_br    = dec_bcast_mispred && !rob_bcast_flush;
  assign issue_block = rob_bcast_flush || dec_bcast_mispred;
  assign lsu_l1_wake_valid = lsu2iss_wake_valid[LSU_LDU_COUNT-1:0];
  assign lsu_l2_wake_valid = lsu2iss_l2spec_mask;
  for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_l1wk
    assign lsu_l1_wake_preg[k] = lsu2iss_wake_preg[k];
    assign lsu_l2_wake_preg[k] = lsu2iss_wake_preg[2*LSU_LDU_COUNT + k];
  end
  always_ff @(posedge clk) begin
    if (!rst_n || rob_bcast_flush) begin
      lsu_l1_prev_valid_q <= '0;
      fast_prev_valid_q   <= '0;
      mul_prev_valid_q    <= '0;
      for (int k = 0; k < LSU_LDU_COUNT; k++) lsu_l1_prev_preg_q[k] <= '0;
      for (int k = 0; k < FAST_UNITS; k++)    fast_prev_preg_q[k]   <= '0;
      for (int k = 0; k < MUL_UNITS; k++)     mul_prev_preg_q[k]    <= '0;
    end else begin
      lsu_l1_prev_valid_q <= lsu_l1_wake_valid;
      fast_prev_valid_q   <= fast_wake_valid;
      for (int k = 0; k < LSU_LDU_COUNT; k++) lsu_l1_prev_preg_q[k] <= lsu_l1_wake_preg[k];
      for (int k = 0; k < FAST_UNITS; k++)    fast_prev_preg_q[k]   <= fast_wake_preg[k];
      for (int k = 0; k < MUL_UNITS; k++) begin
        mul_prev_valid_q[k] <= wake_valid[MUL_WAKE_BASE + k];
        mul_prev_preg_q[k]  <= wake_preg[MUL_WAKE_BASE + k];
      end
    end
  end

  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only ALU-capable ports of grant_fw_* are read
  logic [ISSUE_WIDTH-1:0]       grant_fw_ok_all;
  logic [$clog2(PRF_NUM)-1:0]   grant_fw_preg_all [ISSUE_WIDTH];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [LSU_LDU_COUNT-1:0]     fast_spec_lsu_mask [ALU_NUM];
  logic [ALU_NUM-1:0]           fast_spec_rf_en;
  logic [ALU_NUM-1:0]           alu_rf_cancel;
  assign alu_rf_cancel = prf2iss_rf_cancel[IQ_ALU_PORT_BASE +: ALU_NUM];

  isu_wake_src u_wake_src (
    .clk(clk), .rst_n(rst_n),
    .prf_wake_valid(prf_awake_wake_valid), .prf_wake_preg(prf_awake_wake_preg),
    .exe_div_wake_valid(exe2iss_div_wake_valid), .exe_div_wake_preg(exe2iss_div_wake_preg),
    .cn_port_mask(lsu2iss_cancel_valid),
    .rf_cancel(prf2iss_rf_cancel),
    .cand_valid(cand_valid_all), .grant_valid(grant_valid), .grant_uop(grant_uop),
    .grant_fw_ok(grant_fw_ok_all), .grant_fw_preg(grant_fw_preg_all),
    .grant_spec_mask(grant_spec_mask_all), .grant_rf_park(grant_rf_park_all),
    .flush_all(rob_bcast_flush), .flush_br(flush_br),
    .flush_rob_idx(dec_bcast_redirect_rob_idx), .flush_rob_flag(dec_bcast_redirect_rob_flag),
    .wake_valid(wake_valid), .wake_preg(wake_preg),
    .fast_cancel_raw(fast_cancel_raw),
    .fast_cancel_valid(fast_cancel_valid), .fast_cancel_preg(fast_cancel_preg),
    .fast_spec_lsu_mask(fast_spec_lsu_mask), .fast_spec_rf_en(fast_spec_rf_en),
    .slow_exu_valid(slow_exu_valid), .slow_exu_preg(slow_exu_preg),
    .woken_det_int(woken_det_int), .woken_det_fp(woken_det_fp));

  // ---- Domain-split slow (early) wake-up bitmaps + direct CAM for LSU L1/L2, prf_awake[3:0], WBP[1:0] ----
  // Bypassing late prf_awake (4) and LSU WBP (2) directly to per-slot 8-bit CAM shrinks u_wake_int (11 -> 5)
  // and u_wake_fp (10 -> 4) to early DIV + LSU L3 only, cutting prf_awake -> wait_q from 27 lv -> ~14 lv.
  localparam int LSU_L3_N       = LSU_LDU_COUNT;
  localparam int LSU_WBP_N      = 2;
  localparam int FP_TAGS        = FPRF_NUM;
  localparam int INT_W          = $clog2(PRF_NUM);
  localparam int BUS_SLOW_INT_N = DIV_UNITS + LSU_L3_N;
  localparam int BUS_SLOW_FP_N  = LSU_L3_N;
  localparam int EXT_SLOW_INT_N = LSU_LOAD_WB_WIDTH + DIV_UNITS + LSU_L3_N + LSU_WBP_N;
  localparam int SLOW_INT_ENQ_N = EXT_SLOW_INT_N + MUL_UNITS + 1;

  for (genvar k = 0; k < FAST_UNITS; k++) begin : g_fast_out
    assign fast_wake_valid[k] = wake_valid[FAST_WAKE_BASE + k];
    assign fast_wake_preg[k]  = wake_preg[FAST_WAKE_BASE + k][INT_W-1:0];
  end

  logic [BUS_SLOW_INT_N-1:0] bus_slow_int_valid;
  logic [PRF_IDX_WIDTH-1:0]  bus_slow_int_preg [BUS_SLOW_INT_N];
  logic [EXT_SLOW_INT_N-1:0] ext_slow_int_valid;
  logic [PRF_IDX_WIDTH-1:0]  ext_slow_int_preg [EXT_SLOW_INT_N];
  logic [PRF_NUM-1:0]        woken_ext_int, woken_slow_int;
  logic [FP_TAGS-1:0]        woken_ext_fp, woken_slow_fp;

  // Domain-qualified direct 8-bit CAM channels for late prf_awake[3:0] & LSU WBP[1:0]
  logic [LSU_LOAD_WB_WIDTH-1:0] prf_aw_int_v, prf_aw_fp_v;
  logic [INT_W-1:0]             prf_aw_preg_lo [LSU_LOAD_WB_WIDTH];
  logic [LSU_WBP_N-1:0]         wbp_int_v, wbp_fp_v;
  logic [INT_W-1:0]             wbp_preg_lo [LSU_WBP_N];
  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_paw_dom
    assign prf_aw_int_v[k]   = wake_valid[LD_WAKE_BASE + k] &&
                               (wake_preg[LD_WAKE_BASE + k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign prf_aw_fp_v[k]    = wake_valid[LD_WAKE_BASE + k] &&
                               (wake_preg[LD_WAKE_BASE + k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                               (wake_preg[LD_WAKE_BASE + k] < PRF_IDX_WIDTH'(FP_TAG_BASE + FP_TAGS));
    assign prf_aw_preg_lo[k] = wake_preg[LD_WAKE_BASE + k][INT_W-1:0];
  end
  for (genvar k = 0; k < LSU_WBP_N; k++) begin : g_wbp_dom
    assign wbp_int_v[k]   = lsu2iss_wake_valid[3*LSU_LDU_COUNT + k] &&
                            (lsu2iss_wake_preg[3*LSU_LDU_COUNT + k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign wbp_fp_v[k]    = lsu2iss_wake_valid[3*LSU_LDU_COUNT + k] &&
                            (lsu2iss_wake_preg[3*LSU_LDU_COUNT + k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                            (lsu2iss_wake_preg[3*LSU_LDU_COUNT + k] < PRF_IDX_WIDTH'(FP_TAG_BASE + FP_TAGS));
    assign wbp_preg_lo[k] = lsu2iss_wake_preg[3*LSU_LDU_COUNT + k][INT_W-1:0];
  end

  // Only ALU lanes 0..3 have delayed MUL/DIV EXU bypass wake-ups (lanes 4..5 are plain ALU)
  logic [3:0]       slow_exu_v4;
  logic [INT_W-1:0] slow_exu_p4 [4];
  for (genvar l = 0; l < 4; l++) begin : g_se4
    assign slow_exu_v4[l] = slow_exu_valid[l];
    assign slow_exu_p4[l] = slow_exu_preg[l];
  end
  logic unused_slow_exu_hi;
  always_comb begin
    unused_slow_exu_hi = 1'b0;
    for (int l = 4; l < ALU_NUM; l++) unused_slow_exu_hi ^= slow_exu_valid[l] ^ (^slow_exu_preg[l]);
  end

  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_si_ld
    assign ext_slow_int_valid[k] = wake_valid[LD_WAKE_BASE + k];
    assign ext_slow_int_preg[k]  = wake_preg[LD_WAKE_BASE + k];
  end
  for (genvar k = 0; k < DIV_UNITS; k++) begin : g_si_div
    localparam int B = LSU_LOAD_WB_WIDTH;
    assign ext_slow_int_valid[B + k] = wake_valid[DIV_WAKE_BASE + k];
    assign ext_slow_int_preg[B + k]  = wake_preg[DIV_WAKE_BASE + k];
    assign bus_slow_int_valid[k]     = wake_valid[DIV_WAKE_BASE + k];
    assign bus_slow_int_preg[k]      = wake_preg[DIV_WAKE_BASE + k];
  end
  for (genvar k = 0; k < LSU_L3_N; k++) begin : g_si_l3
    localparam int B = LSU_LOAD_WB_WIDTH + DIV_UNITS;
    assign ext_slow_int_valid[B + k]         = lsu2iss_wake_valid[LSU_LDU_COUNT + k];
    assign ext_slow_int_preg[B + k]          = lsu2iss_wake_preg[LSU_LDU_COUNT + k];
    assign bus_slow_int_valid[DIV_UNITS + k] = lsu2iss_wake_valid[LSU_LDU_COUNT + k];
    assign bus_slow_int_preg[DIV_UNITS + k]  = lsu2iss_wake_preg[LSU_LDU_COUNT + k];
  end
  for (genvar k = 0; k < LSU_WBP_N; k++) begin : g_si_wbp
    localparam int B = LSU_LOAD_WB_WIDTH + DIV_UNITS + LSU_L3_N;
    assign ext_slow_int_valid[B + k] = lsu2iss_wake_valid[3*LSU_LDU_COUNT + k];
    assign ext_slow_int_preg[B + k]  = lsu2iss_wake_preg[3*LSU_LDU_COUNT + k];
  end
  isu_wake_bus #(.N(BUS_SLOW_INT_N), .BASE(0), .TAGS(PRF_NUM)) u_wake_int (
    .wake_valid(bus_slow_int_valid), .wake_preg(bus_slow_int_preg), .woken(woken_ext_int));
  assign woken_slow_int = woken_det_int | woken_ext_int;

  // Compact FP_LAST INT wakeup (at most 1 F2I/FCMP/FCLASS per cycle on FP_LAST's 2 FPW channels)
  localparam int FP_LAST_WAKE_BASE = FP_WAKE_BASE + FP_REQ_UNITS - 1;
  logic [1:0]               fp_last_int_v;
  logic                     fp_int_enq_valid;
  logic [INT_W-1:0]         fp_int_enq_preg;
  for (genvar k = 0; k < 2; k++) begin : g_fpl_int
    assign fp_last_int_v[k] = wake_valid[FP_LAST_WAKE_BASE + k] &&
                              (wake_preg[FP_LAST_WAKE_BASE + k] < PRF_IDX_WIDTH'(PRF_NUM));
  end
  assign fp_int_enq_valid = |fp_last_int_v;
  assign fp_int_enq_preg  = fp_last_int_v[0] ? wake_preg[FP_LAST_WAKE_BASE][INT_W-1:0]
                                             : wake_preg[FP_LAST_WAKE_BASE + 1][INT_W-1:0];
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n) begin
    assert ($onehot0(fp_last_int_v))
      else $error("[isu] FP_LAST had multiple simultaneous INT wakeups: %b", fp_last_int_v);
  end
`endif

  // Domain-qualified 8-bit slow INT channels (14 ch) for direct enq_wake CAM in isu_iq
  // (avoids 256:1 mux on late dis2iss preg)
  logic [SLOW_INT_ENQ_N-1:0] slow_int_enq_v;
  logic [INT_W-1:0]          slow_int_enq_p [SLOW_INT_ENQ_N];
  for (genvar k = 0; k < EXT_SLOW_INT_N; k++) begin : g_si_enq_ext
    assign slow_int_enq_v[k] = ext_slow_int_valid[k] && (ext_slow_int_preg[k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign slow_int_enq_p[k] = ext_slow_int_preg[k][INT_W-1:0];
  end
  for (genvar k = 0; k < MUL_UNITS; k++) begin : g_si_enq_mul
    localparam int B = EXT_SLOW_INT_N;
    assign slow_int_enq_v[B + k] = wake_valid[MUL_WAKE_BASE + k] &&
                                   (wake_preg[MUL_WAKE_BASE + k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign slow_int_enq_p[B + k] = wake_preg[MUL_WAKE_BASE + k][INT_W-1:0];
  end
  assign slow_int_enq_v[EXT_SLOW_INT_N + MUL_UNITS] = fp_int_enq_valid;
  assign slow_int_enq_p[EXT_SLOW_INT_N + MUL_UNITS] = fp_int_enq_preg;

  // Domain-qualified direct LSU L1/L2 wake valid masks (exact match to u_wake_int / u_wake_fp tag ranges).
  // Qualifying lsu_l2_wb_valid into lsu_l2_int_v / lsu_l2_fp_v at ISU top also isolates the shared lsu->dis
  // lsu2iss_wake_valid[8..11] net from per-IQ fanout.
  logic [LSU_LDU_COUNT-1:0] lsu_l2_wb_valid;
  logic [LSU_LDU_COUNT-1:0] lsu_l1_int_v, lsu_l1_fp_v;
  logic [LSU_LDU_COUNT-1:0] lsu_l2_int_v, lsu_l2_fp_v;
  assign lsu_l2_wb_valid = lsu2iss_wake_valid[2*LSU_LDU_COUNT +: LSU_LDU_COUNT];
  for (genvar k = 0; k < LSU_LDU_COUNT; k++) begin : g_lsu_dom
    assign lsu_l1_int_v[k] = lsu_l1_wake_valid[k] && (lsu_l1_wake_preg[k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign lsu_l1_fp_v[k]  = lsu_l1_wake_valid[k] && (lsu_l1_wake_preg[k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                             (lsu_l1_wake_preg[k] < PRF_IDX_WIDTH'(FP_TAG_BASE + FP_TAGS));
    assign lsu_l2_int_v[k] = lsu_l2_wb_valid[k] && (lsu_l2_wake_preg[k] < PRF_IDX_WIDTH'(PRF_NUM));
    assign lsu_l2_fp_v[k]  = lsu_l2_wb_valid[k] && (lsu_l2_wake_preg[k] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                             (lsu_l2_wake_preg[k] < PRF_IDX_WIDTH'(FP_TAG_BASE + FP_TAGS));
  end

  // Compact slow-only INT WB sources for pure-FF wbbyp tracking (zero 256-bit bitmap in IQ slots):
  //   IQ slots reuse byp_q (fast_prev + mul_prev), spec_t1_q (lsu_l1_prev), and lsu_l2_wake_preg[3:0]
  //   with lsu_l2_wb_valid[3:0]; only 2 slow 8-bit channels (div + compacted FP_LAST INT WB) are added.
  logic [FAST_UNITS-1:0]    fast_prev_eff_valid;
  logic [1:0]               wb_slow_valid;
  logic [INT_W-1:0]         wb_slow_preg [2];

  for (genvar k = 0; k < FAST_UNITS; k++) begin : g_fp_eff
    assign fast_prev_eff_valid[k] = fast_prev_valid_q[k] && !fast_cancel_raw[k];
  end
  assign wb_slow_valid[0] = wake_valid[DIV_WAKE_BASE] && (wake_preg[DIV_WAKE_BASE] != '0) &&
                            (wake_preg[DIV_WAKE_BASE] < PRF_IDX_WIDTH'(PRF_NUM));
  assign wb_slow_preg[0]  = wake_preg[DIV_WAKE_BASE][INT_W-1:0];
  assign wb_slow_valid[1] = fp_int_enq_valid && (fp_int_enq_preg != '0);
  assign wb_slow_preg[1]  = fp_int_enq_preg;

  logic [BUS_SLOW_FP_N-1:0] bus_slow_fp_valid;
  logic [PRF_IDX_WIDTH-1:0] bus_slow_fp_preg [BUS_SLOW_FP_N];
  for (genvar k = 0; k < LSU_L3_N; k++) begin : g_sf_l3
    assign bus_slow_fp_valid[k] = lsu2iss_wake_valid[LSU_LDU_COUNT + k];
    assign bus_slow_fp_preg[k]  = lsu2iss_wake_preg[LSU_LDU_COUNT + k];
  end
  isu_wake_bus #(.N(BUS_SLOW_FP_N), .BASE(FP_TAG_BASE), .TAGS(FP_TAGS)) u_wake_fp (
    .wake_valid(bus_slow_fp_valid), .wake_preg(bus_slow_fp_preg), .woken(woken_ext_fp));
  assign woken_slow_fp = woken_det_fp | woken_ext_fp;

  assign iss_awake_wake_valid = wake_valid;
  assign iss_awake_wake_preg  = wake_preg;

  // ---- F/D: FP register-file write-port gate + completion-cycle reservation ----
  logic [ISSUE_WIDTH-1:0] gate_ok_all, fp_ok_all;
  logic [WB_NCLS-1:0]     grant_wb_cls1h_all [ISSUE_WIDTH];
  logic [WB_NCLS-1:0]     wb_cls_free [ISSUE_WIDTH];
  isu_wb_gate u_wb_gate (
    .clk(clk), .rst_n(rst_n), .flush_all(rob_bcast_flush), .cancel_valid(lsu2iss_cancel_valid),
    .cls_1h(grant_wb_cls1h_all), .reserve(grant_valid), .reserve_spec_mask(grant_spec_mask_all),
    .reserve_rf_park(grant_rf_park_all), .rf_cancel(prf2iss_rf_cancel),
    .cls_free(wb_cls_free));
  assign gate_ok_all = fp_ok_all;

  /* verilator lint_off UNUSEDSIGNAL */   // waiver: only FP-capable ports of grant_fpw / grant_fp_cls1h / f1 are read
  logic [ISSUE_WIDTH-1:0] grant_fpw_all, grant_fp_f1_all;
  logic [WB_NCLS-1:0]     grant_fp_cls1h_all [ISSUE_WIDTH];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [6:0]               fp_free1_cls;
  logic [FP_REQ_UNITS-1:0]  c_valid, c_fpw, c_f1, c_ok, c_rf_park, c_rf_cancel;
  logic [LSU_LDU_COUNT-1:0] c_spec_mask [FP_REQ_UNITS];
  logic [WB_NCLS-1:0]       c_cls_1h [FP_REQ_UNITS];
  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_fp_cand
    if (port_has(MASK_FPD, p)) begin : g_cand
      localparam int R = port_rank(MASK_FPD, p);
      assign c_valid[R]     = cand_valid_all[p];
      assign c_fpw[R]       = grant_fpw_all[p];
      assign c_spec_mask[R] = grant_spec_mask_all[p];
      assign c_f1[R]        = grant_fp_f1_all[p];
      assign c_cls_1h[R]    = grant_fp_cls1h_all[p];
      assign c_rf_park[R]   = (p >= IQ_FP_PORT_BASE) ? grant_rf_park_all[p] : 1'b0;
      assign c_rf_cancel[R] = (p >= IQ_FP_PORT_BASE) ? prf2iss_rf_cancel[p] : 1'b0;
      assign fp_ok_all[p]   = c_ok[R];
    end else begin : g_free
      assign fp_ok_all[p] = 1'b1;
    end
  end
  isu_fp_gate #(.NC(FP_REQ_UNITS)) u_gate (
    .clk(clk), .rst_n(rst_n), .flush_all(rob_bcast_flush), .cancel_valid(lsu2iss_cancel_valid),
    .cand_valid(c_valid), .cand_fpw(c_fpw), .cand_spec_mask(c_spec_mask),
    .cand_cls_1h(c_cls_1h), .cand_f1(c_f1),
    .cand_rf_park(c_rf_park), .rf_cancel(c_rf_cancel),
    .fp_free1_cls(fp_free1_cls), .gate_ok(c_ok));

  // ---- iterative FU occupancy (DIV on port 1, FDIV on port ISSUE_WIDTH - 1) ----
  logic                     div_busy_q, div_busy_d;
  logic                     div_rf_park_q, div_rf_park_d;
  logic [LSU_LDU_COUNT-1:0] div_spec_mask_q, div_spec_mask_d;
  logic [ROB_IDX_WIDTH-1:0] div_rob_idx_q, div_rob_idx_d;
  logic                     div_rob_flag_q, div_rob_flag_d;
  logic                     div_iss, div_keep, div_spec_cn;
  always_comb begin
    // Pure-FF div_busy_q feeds iss_cls_free[1][2..3] (zero combinational cancel into IQ_INT0 select);
    // both L1-spec cancel_valid and RR rf_cancel[1] clear div_busy_q at the T+1 clock edge.
    div_spec_cn     = |(div_spec_mask_q & lsu2iss_cancel_valid);
    div_iss         = grant_valid[1] && (grant_uop[1].op == op_t'(dis_pkg::UOP_DIV));
    div_keep        = div_busy_q && !div_spec_cn && !(div_rf_park_q && prf2iss_rf_cancel[1]) &&
                      !exe2iss_div_wb_in2 &&
                      !(flush_br && ttg_rob_younger(div_rob_idx_q, div_rob_flag_q,
                                                    dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag));
    div_busy_d      = rob_bcast_flush ? 1'b0 : (div_iss || div_keep);
    div_rf_park_d   = rob_bcast_flush ? 1'b0 : (div_iss ? grant_rf_park_all[1] : 1'b0);
    div_spec_mask_d = rob_bcast_flush ? '0   : (div_iss ? grant_spec_mask_all[1] : '0);
    div_rob_idx_d   = rob_bcast_flush ? '0   : (div_iss ? grant_uop[1].rob_idx  : (div_keep ? div_rob_idx_q  : '0));
    div_rob_flag_d  = rob_bcast_flush ? 1'b0 : (div_iss ? grant_uop[1].rob_flag : (div_keep ? div_rob_flag_q : 1'b0));
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      div_busy_q      <= 1'b0;
      div_rf_park_q   <= 1'b0;
      div_spec_mask_q <= '0;
      div_rob_idx_q   <= '0;
      div_rob_flag_q  <= 1'b0;
    end else begin
      div_busy_q      <= div_busy_d;
      div_rf_park_q   <= div_rf_park_d;
      div_spec_mask_q <= div_spec_mask_d;
      div_rob_idx_q   <= div_rob_idx_d;
      div_rob_flag_q  <= div_rob_flag_d;
    end
  end

  localparam int FP_LAST = ISSUE_WIDTH - 1;
  logic                     fdiv_busy_q, fdiv_busy_d;
  logic                     fdiv_iss, fdiv_keep, fdiv_spec_cn;
  logic                     fdiv_rf_park_q, fdiv_rf_park_d;
  logic [FP_COUNT_W:0]      fdiv_cnt_q, fdiv_cnt_d, fdiv_lat;
  logic [LSU_LDU_COUNT-1:0] fdiv_spec_mask_q, fdiv_spec_mask_d;
  logic [ROB_IDX_WIDTH-1:0] fdiv_rob_idx_q, fdiv_rob_idx_d;
  logic                     fdiv_rob_flag_q, fdiv_rob_flag_d;
  always_comb begin
    // Pure-FF fdiv_busy_q feeds iss_cls_free[FP_LAST][4..7] (zero combinational cancel into IQ_FP select);
    // both L1-spec cancel_valid and RR rf_cancel[FP_LAST] clear fdiv_cnt_q / fdiv_busy_q at the T+1 clock edge.
    fdiv_spec_cn     = |(fdiv_spec_mask_q & lsu2iss_cancel_valid);
    fdiv_iss         = grant_valid[FP_LAST] && (grant_uop[FP_LAST].op == op_t'(dis_pkg::UOP_FDIV));
    fdiv_lat         = fp_latency(op_t'(dis_pkg::UOP_FDIV), grant_uop[FP_LAST].func7);
    fdiv_keep        = (fdiv_cnt_q > (FP_COUNT_W+1)'(1)) && !fdiv_spec_cn &&
                       !(fdiv_rf_park_q && prf2iss_rf_cancel[FP_LAST]) &&
                       !(flush_br && ttg_rob_younger(fdiv_rob_idx_q, fdiv_rob_flag_q,
                                                     dec_bcast_redirect_rob_idx, dec_bcast_redirect_rob_flag));
    fdiv_cnt_d       = rob_bcast_flush ? '0
                     : fdiv_iss        ? fdiv_lat
                     : fdiv_keep       ? (fdiv_cnt_q - (FP_COUNT_W+1)'(1)) : '0;
    fdiv_busy_d      = rob_bcast_flush ? 1'b0 : (fdiv_iss || fdiv_keep);
    fdiv_rf_park_d   = rob_bcast_flush ? 1'b0 : (fdiv_iss ? grant_rf_park_all[FP_LAST] : 1'b0);
    fdiv_spec_mask_d = rob_bcast_flush ? '0 : (fdiv_iss ? grant_spec_mask_all[FP_LAST] : '0);
    fdiv_rob_idx_d   = rob_bcast_flush ? '0
                     : fdiv_iss        ? grant_uop[FP_LAST].rob_idx
                     : fdiv_keep       ? fdiv_rob_idx_q : '0;
    fdiv_rob_flag_d  = rob_bcast_flush ? 1'b0
                     : fdiv_iss        ? grant_uop[FP_LAST].rob_flag
                     : fdiv_keep       ? fdiv_rob_flag_q : 1'b0;
  end
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fdiv_busy_q      <= 1'b0;
      fdiv_cnt_q       <= '0;
      fdiv_rf_park_q   <= 1'b0;
      fdiv_spec_mask_q <= '0;
      fdiv_rob_idx_q   <= '0;
      fdiv_rob_flag_q  <= 1'b0;
    end else begin
      fdiv_busy_q      <= fdiv_busy_d;
      fdiv_cnt_q       <= fdiv_cnt_d;
      fdiv_rf_park_q   <= fdiv_rf_park_d;
      fdiv_spec_mask_q <= fdiv_spec_mask_d;
      fdiv_rob_idx_q   <= fdiv_rob_idx_d;
      fdiv_rob_flag_q  <= fdiv_rob_flag_d;
    end
  end
`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n && fdiv_busy_q && fdiv_iss) $error("isu: FDIV re-issued while busy");
  always_ff @(posedge clk) if (rst_n && (fdiv_busy_q != (fdiv_cnt_q != '0)))
    $error("isu: fdiv_busy_q=%0b mismatch fdiv_cnt_q=%0d", fdiv_busy_q, fdiv_cnt_q);
`endif

`ifndef SYNTHESIS
  always_ff @(posedge clk) if (rst_n && div_busy_q && div_iss) $error("isu: DIV re-issued while busy");
`endif

  logic [WB_NCLS-1:0] iss_cls_free [ISSUE_WIDTH];
  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_icf
    for (genvar c = 0; c < WB_NCLS; c++) begin : g_c
      if (p == 1 && c == 0) begin : g_div_alu
        assign iss_cls_free[p][c] = wb_cls_free[p][c] && !exe2iss_div_wb_in2;
      end else if (p == 1 && (c == 2 || c == 3)) begin : g_div_busy
        assign iss_cls_free[p][c] = wb_cls_free[p][c] && !div_busy_q;
      end else if ((p == ISSUE_WIDTH - 1) && (c >= 4 && c <= 7)) begin : g_fdiv_busy
        assign iss_cls_free[p][c] = wb_cls_free[p][c] && !fdiv_busy_q;
      end else begin : g_pass
        assign iss_cls_free[p][c] = wb_cls_free[p][c];
      end
    end
  end

  // ---- Shared AGU 2/3 arbitration wires between IQ_LD0(20), IQ_LD1(20), and IQ_STA(24) ----
  localparam int AGU2_P = IQ_AGU_PORT_BASE + 2; // 8: shared LD0.p1 > STA.p1 (when AGU3 busy)
  localparam int AGU3_P = IQ_AGU_PORT_BASE + 3; // 9: shared LD1.p1 > STA.p1

  /* verilator lint_off UNUSEDSIGNAL */  // waiver: bit [0] read only by `ifndef SYNTHESIS ld_head_bypass mutex SVA
  logic [1:0]               ld0_sel_valid, ld1_sel_valid;
  /* verilator lint_on UNUSEDSIGNAL */
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: sta_sel_valid unused (AGU 2/3 mux is driven by ld0/ld1_sel_valid)
  logic [1:0]               sta_sel_valid;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                     ld0_p1_valid, ld0_p1_cand, ld1_p1_valid, ld1_p1_cand, sta_p1_valid, sta_p1_cand;
  isu_uop_t                 ld0_p1_uop, ld1_p1_uop, sta_p1_uop;
  logic [ALU_NUM-1:0]       ld0_p1_byp1, ld0_p1_byp2, ld1_p1_byp1, ld1_p1_byp2, sta_p1_byp1, sta_p1_byp2;
  logic                     ld0_p1_lsubyp1, ld0_p1_lsubyp2, ld1_p1_lsubyp1, ld1_p1_lsubyp2;
  logic                     sta_p1_lsubyp1, sta_p1_lsubyp2;
  logic                     ld0_p1_wbbyp1, ld0_p1_wbbyp2, ld1_p1_wbbyp1, ld1_p1_wbbyp2;
  logic                     sta_p1_wbbyp1, sta_p1_wbbyp2;
  logic                     ld0_p1_rf_park, ld1_p1_rf_park, sta_p1_rf_park;
  logic [LSU_LDU_COUNT-1:0] ld0_p1_spec_mask, ld1_p1_spec_mask, sta_p1_spec_mask;
  // Track which physical shared AGU (AGU2 vs AGU3) received IQ_STA.p1 last cycle for exact 1-cycle RR rf_cancel routing
  logic                     sta1_on_agu2_q, sta1_on_agu2_d;
  assign sta1_on_agu2_d = (rob_bcast_flush || flush_br) ? 1'b0 : (sta_p1_valid && ld1_sel_valid[1]);
  always_ff @(posedge clk) begin
    if (!rst_n) sta1_on_agu2_q <= 1'b0;
    else        sta1_on_agu2_q <= sta1_on_agu2_d;
  end

  // ---- one instance per physical issue queue (7: INT0, LD0, LD1, STA, STD, FP, INT1) ----
  for (genvar q = 0; q < IQ_NUM; q++) begin : g_iq
    localparam int SIZE     = iq_size(q);
    localparam int NP       = iq_port_num(q);
    localparam int EW       = iq_enq_width(q);
    localparam bit IS_LD_Q  = (q == IQ_LD0) || (q == IQ_LD1);
    localparam bit IS_MEM_Q = IS_LD_Q || (q == IQ_STA);

    logic [EW-1:0]            enq_valid;
    isu_enq_t                 enq [EW];
    logic [READY_NUM_W-1:0]   iq_ready_num;
    /* verilator lint_off UNUSEDSIGNAL */  // waiver: sel_valid_out read only by IQ_LD0/LD1/STA
    logic [NP-1:0]            g_sel_valid;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [NP-1:0]            g_valid, g_cand, g_gate_ok, g_rf_cn;
    logic [WB_NCLS-1:0]       g_cls_free [NP];
    isu_uop_t                 g_uop [NP];
    logic [ALU_NUM-1:0]       g_byp1 [NP];
    logic [ALU_NUM-1:0]       g_byp2 [NP];
    logic [NP-1:0]            g_lsubyp1, g_lsubyp2, g_wbbyp1, g_wbbyp2, g_rf_park;
    logic [LSU_LDU_COUNT-1:0] g_spec_mask [NP];
    /* verilator lint_off UNUSEDSIGNAL */  // waiver: non-FP/non-ALU ports of split mem IQs tie off at shared AGU mux
    logic [NP-1:0]            g_lsubyp3, g_fpw, g_fp_f1, g_fw_ok;
    logic [INT_W-1:0]         g_fw_preg [NP];
    logic [WB_NCLS-1:0]       g_fp_cls1h [NP], g_wb_cls1h [NP];
    /* verilator lint_on UNUSEDSIGNAL */

    for (genvar w = 0; w < EW; w++) begin : g_enq
      localparam int DW_IDX = q * IQ_DISPATCH_WIDTH + w;
      dis_iss_uop_t req_u;
      assign req_u        = dis_iss_uop_t'(dis2iss_req_uop[DW_IDX * DIS_ISS_UOP_W +: DIS_ISS_UOP_W]);
      assign enq_valid[w] = dis2iss_req_valid[DW_IDX];
      assign enq[w] = '{
        uop: '{
          dest_preg:   req_u.dest_preg,
          src1_preg:   req_u.src1_preg,
          src2_preg:   req_u.src2_preg,
          src3_preg:   req_u.src3_preg,
          ftq_idx:     req_u.ftq_idx,
          ftq_offset:  req_u.ftq_offset,
          is_atomic:   req_u.is_atomic,
          dest_en:     req_u.dest_en,
          src1_en:     req_u.src1_en,
          src2_en:     req_u.src2_en,
          src3_en:     req_u.src3_en,
          dest_fp:     req_u.dest_fp,
          src1_fp:     req_u.src1_fp,
          src2_fp:     req_u.src2_fp,
          src1_is_pc:  req_u.src1_is_pc,
          src2_is_imm: req_u.src2_is_imm,
          is_word:     req_u.is_word,
          func3:       req_u.func3,
          func7:       req_u.func7,
          imm:         req_u.imm,
          csr_idx:     req_u.csr_idx,
          rob_idx:     req_u.rob_idx,
          stq_idx:     req_u.stq_idx,
          stq_flag:    req_u.stq_flag,
          ldq_idx:     req_u.ldq_idx,
          rob_flag:    req_u.rob_flag,
          op:          req_u.op
        },
        src1_busy: req_u.src1_busy,
        src2_busy: req_u.src2_busy,
        src3_busy: req_u.src3_busy
      };
    end

    for (genvar p = 0; p < NP; p++) begin : g_port
      localparam int PP = iq_port(q, p);
      if (q == IQ_STA && p == 1) begin : g_sta_p1_in
        assign g_gate_ok[p]  = !ld1_sel_valid[1] || !ld0_sel_valid[1];
        assign g_cls_free[p] = iss_cls_free[AGU3_P];
        assign g_rf_cn[p]    = sta1_on_agu2_q ? prf2iss_rf_cancel[AGU2_P] : prf2iss_rf_cancel[AGU3_P];
      end else begin : g_norm_in
        assign g_gate_ok[p]  = gate_ok_all[PP];
        assign g_cls_free[p] = iss_cls_free[PP];
        assign g_rf_cn[p]    = prf2iss_rf_cancel[PP];
      end
      if (!(IS_MEM_Q && p == 1)) begin : g_direct_out
        assign grant_valid[PP]           = g_valid[p];
        assign cand_valid_all[PP]        = g_cand[p];
        assign grant_uop[PP]             = g_uop[p];
        assign grant_src1_byp[PP]        = g_byp1[p];
        assign grant_src2_byp[PP]        = g_byp2[p];
        assign grant_src1_lsubyp_all[PP] = g_lsubyp1[p];
        assign grant_src2_lsubyp_all[PP] = g_lsubyp2[p];
        assign grant_src3_lsubyp_all[PP] = g_lsubyp3[p];
        assign grant_src1_wbbyp_all[PP]  = g_wbbyp1[p];
        assign grant_src2_wbbyp_all[PP]  = g_wbbyp2[p];
        assign grant_rf_park_all[PP]     = g_rf_park[p];
        assign grant_spec_mask_all[PP]   = g_spec_mask[p];
        assign grant_fpw_all[PP]         = g_fpw[p];
        assign grant_fp_f1_all[PP]       = g_fp_f1[p];
        assign grant_fp_cls1h_all[PP]    = g_fp_cls1h[p];
        assign grant_wb_cls1h_all[PP]    = g_wb_cls1h[p];
        assign grant_fw_ok_all[PP]       = g_fw_ok[p];
        assign grant_fw_preg_all[PP]     = g_fw_preg[p];
      end
    end

    if (q == IQ_LD0) begin : g_ld0_sh
      assign ld0_sel_valid    = g_sel_valid;
      assign ld0_p1_valid     = g_valid[1];
      assign ld0_p1_cand      = g_cand[1];
      assign ld0_p1_uop       = g_uop[1];
      assign ld0_p1_byp1      = g_byp1[1];
      assign ld0_p1_byp2      = g_byp2[1];
      assign ld0_p1_lsubyp1   = g_lsubyp1[1];
      assign ld0_p1_lsubyp2   = g_lsubyp2[1];
      assign ld0_p1_wbbyp1    = g_wbbyp1[1];
      assign ld0_p1_wbbyp2    = g_wbbyp2[1];
      assign ld0_p1_rf_park   = g_rf_park[1];
      assign ld0_p1_spec_mask = g_spec_mask[1];
    end else if (q == IQ_LD1) begin : g_ld1_sh
      assign ld1_sel_valid    = g_sel_valid;
      assign ld1_p1_valid     = g_valid[1];
      assign ld1_p1_cand      = g_cand[1];
      assign ld1_p1_uop       = g_uop[1];
      assign ld1_p1_byp1      = g_byp1[1];
      assign ld1_p1_byp2      = g_byp2[1];
      assign ld1_p1_lsubyp1   = g_lsubyp1[1];
      assign ld1_p1_lsubyp2   = g_lsubyp2[1];
      assign ld1_p1_wbbyp1    = g_wbbyp1[1];
      assign ld1_p1_wbbyp2    = g_wbbyp2[1];
      assign ld1_p1_rf_park   = g_rf_park[1];
      assign ld1_p1_spec_mask = g_spec_mask[1];
    end else if (q == IQ_STA) begin : g_sta_sh
      assign sta_sel_valid    = g_sel_valid;
      assign sta_p1_valid     = g_valid[1];
      assign sta_p1_cand      = g_cand[1];
      assign sta_p1_uop       = g_uop[1];
      assign sta_p1_byp1      = g_byp1[1];
      assign sta_p1_byp2      = g_byp2[1];
      assign sta_p1_lsubyp1   = g_lsubyp1[1];
      assign sta_p1_lsubyp2   = g_lsubyp2[1];
      assign sta_p1_wbbyp1    = g_wbbyp1[1];
      assign sta_p1_wbbyp2    = g_wbbyp2[1];
      assign sta_p1_rf_park   = g_rf_park[1];
      assign sta_p1_spec_mask = g_spec_mask[1];
    end

    assign iss2dis_ready_num[q] = iq_ready_num;

    isu_iq #(.SIZE(SIZE), .DW(EW), .NP(NP), .QID(q),
             .AGE_EN(IS_MEM_Q || (q == IQ_INT0) || (q == IQ_INT1)),
             .CAP_READY(!IS_MEM_Q),
             .HAS_SRC2(!IS_MEM_Q),
             .HAS_SRC3(q == IQ_FP),
             .HAS_CANCEL(1'b1),
             .SRC1_DOM((q == IQ_FP) ? 1 : 0),
             .SRC2_DOM((q == IQ_FP) ? 1 : ((q == IQ_STD) ? 2 : 0)),
             .FP_TAGS(FP_TAGS), .INT_W(INT_W), .CANCEL_N(CANCEL_N),
             .SLOW_INT_N(SLOW_INT_ENQ_N)) u_iq (
      .clk(clk), .rst_n(rst_n), .enq_valid(enq_valid), .enq(enq),
      .woken_slow_int(woken_slow_int), .woken_slow_fp(woken_slow_fp),
      .slow_int_enq_v(slow_int_enq_v), .slow_int_enq_p(slow_int_enq_p),
      .lsu_l1_int_v(lsu_l1_int_v), .lsu_l1_fp_v(lsu_l1_fp_v),
      .lsu_l2_int_v(lsu_l2_int_v), .lsu_l2_fp_v(lsu_l2_fp_v),
      .prf_aw_int_v(prf_aw_int_v), .prf_aw_fp_v(prf_aw_fp_v), .prf_aw_preg_lo(prf_aw_preg_lo),
      .wbp_int_v(wbp_int_v), .wbp_fp_v(wbp_fp_v), .wbp_preg_lo(wbp_preg_lo),
      .wb_slow_valid(wb_slow_valid), .wb_slow_preg(wb_slow_preg),
      .fast_prev_valid(fast_prev_eff_valid), .fast_prev_preg(fast_prev_preg_q),
      .mul_prev_valid(mul_prev_valid_q), .mul_prev_preg(mul_prev_preg_q),
      .lsu_l1_wake_valid(lsu_l1_wake_valid), .lsu_l1_wake_preg(lsu_l1_wake_preg),
      .lsu_l2_wake_valid(lsu_l2_wake_valid), .lsu_l2_wake_preg(lsu_l2_wake_preg),
      .lsu_l1_prev_valid(lsu_l1_prev_valid_q), .lsu_l1_prev_preg(lsu_l1_prev_preg_q),
      .slow_exu_valid(slow_exu_v4), .slow_exu_preg(slow_exu_p4),
      .fast_valid(fast_wake_valid), .fast_preg(fast_wake_preg),
      .gate_ok(g_gate_ok), .cls_free(g_cls_free),
      .fp_free1_cls(fp_free1_cls),
      .ld_budget((q == IQ_LD0) ? mem_ld0_budget : ((q == IQ_LD1) ? mem_ld1_budget : 2'd2)),
      .ld_head_bypass(IS_LD_Q ? mem_ld_head_bypass : 1'b0),
      .ld_head_rob_idx(rob_bcast_head_incomplete_rob_idx),
      .issue_block(issue_block), .flush_all(rob_bcast_flush), .flush_br(flush_br),
      .flush_rob_idx(dec_bcast_redirect_rob_idx), .flush_rob_flag(dec_bcast_redirect_rob_flag),
      .cancel_valid(lsu2iss_cancel_valid), .cancel_preg(lsu2iss_cancel_preg),
      .fast_cancel_raw(fast_cancel_raw),
      .fast_spec_lsu_mask(fast_spec_lsu_mask), .fast_spec_rf_en(fast_spec_rf_en),
      .alu_rf_cancel(alu_rf_cancel),
      .fast_cancel_valid_chk(fast_cancel_valid), .fast_cancel_preg_chk(fast_cancel_preg),
      .rf_cn_mask(g_rf_cn),
      .ready_num(iq_ready_num), .sel_valid_out(g_sel_valid), .cand_valid(g_cand), .grant_valid(g_valid),
      .grant_uop(g_uop), .grant_src1_byp(g_byp1), .grant_src2_byp(g_byp2),
      .grant_src1_lsubyp(g_lsubyp1), .grant_src2_lsubyp(g_lsubyp2), .grant_src3_lsubyp(g_lsubyp3),
      .grant_src1_wbbyp(g_wbbyp1), .grant_src2_wbbyp(g_wbbyp2), .grant_rf_park(g_rf_park),
      .grant_spec_mask(g_spec_mask),
      .grant_fpw(g_fpw), .grant_fp_cls1h(g_fp_cls1h), .grant_wb_cls1h(g_wb_cls1h), .grant_fp_f1(g_fp_f1),
      .grant_fw_ok(g_fw_ok), .grant_fw_preg(g_fw_preg));
  end

  // ---- Shared AGU 2 (LD0.p1 > STA.p1 when AGU 3 busy) and AGU 3 (LD1.p1 > STA.p1) 2:1 output muxes ----
  // Select control ld0_sel_valid[1] / ld1_sel_valid[1] derives from early L/H has_two (~95ps, well before payload).
  assign grant_valid[AGU2_P]           = ld0_sel_valid[1] ? ld0_p1_valid : (ld1_sel_valid[1] ? sta_p1_valid : 1'b0);
  assign cand_valid_all[AGU2_P]        = ld0_sel_valid[1] ? ld0_p1_cand  : (ld1_sel_valid[1] ? sta_p1_cand  : 1'b0);
  assign grant_uop[AGU2_P]             = ld0_sel_valid[1] ? ld0_p1_uop       : sta_p1_uop;
  assign grant_src1_byp[AGU2_P]        = ld0_sel_valid[1] ? ld0_p1_byp1      : sta_p1_byp1;
  assign grant_src2_byp[AGU2_P]        = ld0_sel_valid[1] ? ld0_p1_byp2      : sta_p1_byp2;
  assign grant_src1_lsubyp_all[AGU2_P] = ld0_sel_valid[1] ? ld0_p1_lsubyp1   : sta_p1_lsubyp1;
  assign grant_src2_lsubyp_all[AGU2_P] = ld0_sel_valid[1] ? ld0_p1_lsubyp2   : sta_p1_lsubyp2;
  assign grant_src3_lsubyp_all[AGU2_P] = 1'b0;
  assign grant_src1_wbbyp_all[AGU2_P]  = ld0_sel_valid[1] ? ld0_p1_wbbyp1    : sta_p1_wbbyp1;
  assign grant_src2_wbbyp_all[AGU2_P]  = ld0_sel_valid[1] ? ld0_p1_wbbyp2    : sta_p1_wbbyp2;
  assign grant_rf_park_all[AGU2_P]     = ld0_sel_valid[1] ? ld0_p1_rf_park   : sta_p1_rf_park;
  assign grant_spec_mask_all[AGU2_P]   = ld0_sel_valid[1] ? ld0_p1_spec_mask : sta_p1_spec_mask;
  assign grant_fpw_all[AGU2_P]         = 1'b0;
  assign grant_fp_f1_all[AGU2_P]       = 1'b1;
  assign grant_fp_cls1h_all[AGU2_P]    = '0;
  assign grant_wb_cls1h_all[AGU2_P]    = '0;
  assign grant_fw_ok_all[AGU2_P]       = 1'b0;
  assign grant_fw_preg_all[AGU2_P]     = '0;

  assign grant_valid[AGU3_P]           = ld1_sel_valid[1] ? ld1_p1_valid     : sta_p1_valid;
  assign cand_valid_all[AGU3_P]        = ld1_sel_valid[1] ? ld1_p1_cand      : sta_p1_cand;
  assign grant_uop[AGU3_P]             = ld1_sel_valid[1] ? ld1_p1_uop       : sta_p1_uop;
  assign grant_src1_byp[AGU3_P]        = ld1_sel_valid[1] ? ld1_p1_byp1      : sta_p1_byp1;
  assign grant_src2_byp[AGU3_P]        = ld1_sel_valid[1] ? ld1_p1_byp2      : sta_p1_byp2;
  assign grant_src1_lsubyp_all[AGU3_P] = ld1_sel_valid[1] ? ld1_p1_lsubyp1   : sta_p1_lsubyp1;
  assign grant_src2_lsubyp_all[AGU3_P] = ld1_sel_valid[1] ? ld1_p1_lsubyp2   : sta_p1_lsubyp2;
  assign grant_src3_lsubyp_all[AGU3_P] = 1'b0;
  assign grant_src1_wbbyp_all[AGU3_P]  = ld1_sel_valid[1] ? ld1_p1_wbbyp1    : sta_p1_wbbyp1;
  assign grant_src2_wbbyp_all[AGU3_P]  = ld1_sel_valid[1] ? ld1_p1_wbbyp2    : sta_p1_wbbyp2;
  assign grant_rf_park_all[AGU3_P]     = ld1_sel_valid[1] ? ld1_p1_rf_park   : sta_p1_rf_park;
  assign grant_spec_mask_all[AGU3_P]   = ld1_sel_valid[1] ? ld1_p1_spec_mask : sta_p1_spec_mask;
  assign grant_fpw_all[AGU3_P]         = 1'b0;
  assign grant_fp_f1_all[AGU3_P]       = 1'b1;
  assign grant_fp_cls1h_all[AGU3_P]    = '0;
  assign grant_wb_cls1h_all[AGU3_P]    = '0;
  assign grant_fw_ok_all[AGU3_P]       = 1'b0;
  assign grant_fw_preg_all[AGU3_P]     = '0;

`ifndef SYNTHESIS
  logic ld_bgt_grants_ok;
  always_comb begin
    int ld_grants, max_ld;
    ld_grants = int'(grant_valid[IQ_AGU_PORT_BASE + 0]) + int'(grant_valid[IQ_AGU_PORT_BASE + 1]) +
                int'(grant_valid[AGU2_P] && ld0_sel_valid[1]) +
                int'(grant_valid[AGU3_P] && ld1_sel_valid[1]);
    max_ld = (mem_ld_budget != 3'd0) ? int'(mem_ld_budget) : (mem_ld_head_bypass ? 1 : 0);
    ld_bgt_grants_ok = (ld_grants <= max_ld);
  end
  assert property (@(posedge clk) disable iff (!rst_n)
    ({1'b0, mem_ld0_budget} + {1'b0, mem_ld1_budget}) == mem_ld_budget)
    else $error("[isu] ld0_budget(%0d) + ld1_budget(%0d) != ld_budget(%0d)",
                mem_ld0_budget, mem_ld1_budget, mem_ld_budget);
  assert property (@(posedge clk) disable iff (!rst_n)
    !(mem_ld_head_bypass && ld0_sel_valid[0] && ld1_sel_valid[0]))
    else $error("[isu] duplicate head_incomplete_rob_idx match across IQ_LD0 and IQ_LD1");
  assert property (@(posedge clk) disable iff (!rst_n) ld_bgt_grants_ok)
    else $error("[isu] ReplayQueue load budget overflow");
`endif

  assign iss2prf_valid          = grant_valid;
  assign iss2prf_src1_byp       = grant_src1_byp;
  assign iss2prf_src2_byp       = grant_src2_byp;
  assign iss2prf_src1_lsubyp    = grant_src1_lsubyp_all;
  assign iss2prf_src2_lsubyp    = grant_src2_lsubyp_all;
  assign iss2prf_src3_lsubyp    = grant_src3_lsubyp_all;
  assign iss2prf_src1_wbbyp     = grant_src1_wbbyp_all;
  assign iss2prf_src2_wbbyp     = grant_src2_wbbyp_all;
  assign iss2prf_spec_mask      = grant_spec_mask_all;
  assign iss_awake_cancel_valid = fast_cancel_valid;
  assign iss_awake_cancel_preg  = fast_cancel_preg;
  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_prf
    assign iss2prf_uop[p] = grant_uop[p];
  end

endmodule

`default_nettype wire
