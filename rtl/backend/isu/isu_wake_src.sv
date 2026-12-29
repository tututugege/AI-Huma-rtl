// Ref: back-end/Isu.cpp  Isu::comb_awake, Isu::comb_calc_latency_next, Isu::get_latency
`default_nettype none

// The 21 wake-up channels broadcast on iss_awake (WAKE_NUM = MAX_WAKEUP_PORTS), in fixed positions:
//   LD (4): load write-back wake-ups from the PRF     MUL (2): MUL pipe end     DIV (1): the EXU's DIV early wake-up
//   FAST (6): one per ALU-capable port, single-cycle uops granted this cycle
//   FPW (FPW_CH = 8): delayed wake-ups of FMA / FMISC / FDIV / I2F (per-port countdown slots, compacted)
// MUL / FP uops granted this cycle are put into their delayed wake-up structure (visible from the next cycle).
module isu_wake_src
  import ttg_cfg_pkg::*;
  import isu_pkg::*, ttg_util_pkg::ttg_rob_younger;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [LSU_LOAD_WB_WIDTH-1:0] prf_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] prf_wake_preg [LSU_LOAD_WB_WIDTH],
  input  logic                         exe_div_wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0]     exe_div_wake_preg,
  input  logic [LSU_LDU_COUNT-1:0]     cn_port_mask,
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: ports that cannot start a delayed-wake op are not read
  input  logic [ISSUE_WIDTH-1:0]       rf_cancel,
  // pre-fp-gate grants (equal to grant_valid for single-cycle ALU ops)
  input  logic [ISSUE_WIDTH-1:0]       cand_valid,
  input  logic [ISSUE_WIDTH-1:0]       grant_valid,   // grants of every issue port
  input  isu_uop_t [ISSUE_WIDTH-1:0]   grant_uop,
  input  logic [ISSUE_WIDTH-1:0]       grant_fw_ok,   // pre-decoded single-cycle fast-wake enable
  input  logic [$clog2(PRF_NUM)-1:0]   grant_fw_preg [ISSUE_WIDTH], // dedicated INT dest_preg for fast wakeup
  input  logic [LSU_LDU_COUNT-1:0]     grant_spec_mask [ISSUE_WIDTH],
  input  logic [ISSUE_WIDTH-1:0]       grant_rf_park,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic                         flush_all,
  input  logic                         flush_br,
  input  logic [ROB_IDX_WIDTH-1:0]     flush_rob_idx,
  input  logic                         flush_rob_flag,
  output logic [WAKE_NUM-1:0]          wake_valid,
  output logic [PRF_IDX_WIDTH-1:0]     wake_preg [WAKE_NUM],
  output logic [ALU_NUM-1:0]           fast_cancel_raw,
  output logic [ALU_NUM-1:0]           fast_cancel_valid,
  output logic [PRF_IDX_WIDTH-1:0]     fast_cancel_preg [ALU_NUM],
  // Pure-FF per-ALU-lane speculative cancel masks for t=0 pre-masked port_cn in isu_iq_store
  output logic [LSU_LDU_COUNT-1:0]     fast_spec_lsu_mask [ALU_NUM],
  output logic [ALU_NUM-1:0]           fast_spec_rf_en,
  // Per-ALU-lane registered EXU bypass wake-up (MUL on lanes 0,2) for wakeup-driven bypass masks
  output logic [ALU_NUM-1:0]           slow_exu_valid,
  output logic [$clog2(PRF_NUM)-1:0]   slow_exu_preg [ALU_NUM],
  // T-1 pre-decoded pure-FF delayed wakeup bitmaps (strictly 0-cycle):
  //   woken_det_int: MUL (2) + FP_LAST INT (2) -> PRF_NUM (256b)
  //   woken_det_fp:  all FP_REQ_UNITS (6 compacted channels) -> FPRF_NUM (160b)
  output logic [PRF_NUM-1:0]           woken_det_int,
  output logic [FPRF_NUM-1:0]          woken_det_fp
);

  // ---- load channels: straight from the PRF ----
  for (genvar k = 0; k < LSU_LOAD_WB_WIDTH; k++) begin : g_ld
    assign wake_valid[LD_WAKE_BASE + k] = prf_wake_valid[k];
    assign wake_preg[LD_WAKE_BASE + k]  = prf_wake_preg[k];
  end

  // ---- delayed-wake requests: granted uops with a destination whose op class has latency > 1 ----
  localparam int MUL_CN_W = LSU_LDU_COUNT + MUL_UNITS;
  logic [MUL_UNITS-1:0]     mul_req_valid;
  logic [PRF_IDX_WIDTH-1:0] mul_req_preg [MUL_UNITS];
  logic [ROB_IDX_WIDTH-1:0] mul_req_rob_idx [MUL_UNITS];
  logic [MUL_UNITS-1:0]     mul_req_rob_flag;
  logic [MUL_CN_W-1:0]      mul_req_spec_mask [MUL_UNITS];
  logic [MUL_CN_W-1:0]      mul_cn_mask;
  assign mul_cn_mask[LSU_LDU_COUNT-1:0] = cn_port_mask;

  logic [ALU_NUM-1:0]       fast_spec_v_q, fast_spec_v_d;
  logic [ALU_NUM-1:0]       fast_rf_park_q, fast_rf_park_d;
  logic [LSU_LDU_COUNT-1:0] fast_spec_mask_q [ALU_NUM], fast_spec_mask_d [ALU_NUM];
  logic [PRF_IDX_WIDTH-1:0] fast_spec_preg_q [ALU_NUM], fast_spec_preg_d [ALU_NUM];
  logic [ROB_IDX_WIDTH-1:0] fast_spec_ridx_q [ALU_NUM], fast_spec_ridx_d [ALU_NUM];
  logic [ALU_NUM-1:0]       fast_spec_rflag_q, fast_spec_rflag_d;

  always_comb begin
    for (int a = 0; a < ALU_NUM; a++) begin
      fast_spec_lsu_mask[a] = fast_spec_v_q[a] ? fast_spec_mask_q[a] : '0;
      fast_spec_rf_en[a]    = fast_spec_v_q[a] && fast_rf_park_q[a];
      fast_cancel_raw[a]    = fast_spec_v_q[a] &&
                              ((|(fast_spec_mask_q[a] & cn_port_mask)) ||
                               (fast_rf_park_q[a] && rf_cancel[IQ_ALU_PORT_BASE + a]));
      fast_cancel_valid[a] = fast_cancel_raw[a] && !flush_all &&
                             !(flush_br && ttg_rob_younger(fast_spec_ridx_q[a], fast_spec_rflag_q[a],
                                                           flush_rob_idx, flush_rob_flag));
      fast_cancel_preg[a]  = fast_spec_preg_q[a];
    end
  end

  // Only a port whose capability includes the class can be granted such a uop, so requests come from those ports only.
  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_port
    if (port_has(MASK_MUL, p)) begin : g_mul
      localparam int R = port_rank(MASK_MUL, p);
      logic [MUL_UNITS-1:0] r_oh;
      assign r_oh                 = MUL_UNITS'(1) << R;
      assign mul_cn_mask[LSU_LDU_COUNT + R] = rf_cancel[p];
      assign mul_req_valid[R]     = (MUL_DELAYED != 0) && grant_valid[p] && grant_uop[p].dest_en &&
                                    (grant_uop[p].op == op_t'(dis_pkg::UOP_MUL));
      assign mul_req_preg[R]      = grant_uop[p].dest_preg;
      assign mul_req_rob_idx[R]   = grant_uop[p].rob_idx;
      assign mul_req_rob_flag[R]  = grant_uop[p].rob_flag;
      assign mul_req_spec_mask[R] = {grant_rf_park[p] ? r_oh : '0, grant_spec_mask[p]};
    end
    // fast wake-up: single-cycle uop with a destination (dedicated 9b mux, decoupled from 138b grant_uop)
    if (port_has(MASK_ALU, p)) begin : g_fast
      localparam int R = port_rank(MASK_ALU, p);
      assign wake_valid[FAST_WAKE_BASE + R] = cand_valid[p] && grant_fw_ok[p];
      assign wake_preg[FAST_WAKE_BASE + R]  = PRF_IDX_WIDTH'(grant_fw_preg[p]);
      assign fast_spec_v_d[R]     = !flush_all && grant_valid[p] && grant_fw_ok[p] &&
                                    ((|grant_spec_mask[p]) || grant_rf_park[p]);
      assign fast_rf_park_d[R]    = grant_rf_park[p];
      assign fast_spec_mask_d[R]  = grant_spec_mask[p];
      assign fast_spec_preg_d[R]  = PRF_IDX_WIDTH'(grant_fw_preg[p]);
      assign fast_spec_ridx_d[R]  = grant_uop[p].rob_idx;
      assign fast_spec_rflag_d[R] = grant_uop[p].rob_flag;
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      fast_spec_v_q     <= '0;
      fast_rf_park_q    <= '0;
      fast_spec_rflag_q <= '0;
      for (int a = 0; a < ALU_NUM; a++) begin
        fast_spec_mask_q[a] <= '0;
        fast_spec_preg_q[a] <= '0;
        fast_spec_ridx_q[a] <= '0;
      end
    end else begin
      fast_spec_v_q     <= fast_spec_v_d;
      fast_rf_park_q    <= fast_rf_park_d;
      fast_spec_rflag_q <= fast_spec_rflag_d;
      for (int a = 0; a < ALU_NUM; a++) begin
        fast_spec_mask_q[a] <= fast_spec_mask_d[a];
        fast_spec_preg_q[a] <= fast_spec_preg_d[a];
        fast_spec_ridx_q[a] <= fast_spec_ridx_d[a];
      end
    end
  end

  // ---- F/D: delayed wake-ups of the FP units (and of I2F on the integer ports), countdown slots ----
  localparam int FP_CN_W = LSU_LDU_COUNT + 1;
  logic [FP_REQ_UNITS-1:0]  fp_req_valid;
  logic [PRF_IDX_WIDTH-1:0] fp_req_preg [FP_REQ_UNITS];
  logic [ROB_IDX_WIDTH-1:0] fp_req_rob_idx [FP_REQ_UNITS];
  logic [FP_REQ_UNITS-1:0]  fp_req_rob_flag;
  logic [FP_COUNT_W-1:0]    fp_req_count [FP_REQ_UNITS];
  logic [FP_CN_W-1:0]       fp_req_spec_mask [FP_REQ_UNITS];
  logic [FP_CN_W-1:0]       fp_cn_mask       [FP_REQ_UNITS];
  for (genvar p = 0; p < ISSUE_WIDTH; p++) begin : g_fp_port_req
    if (port_has(MASK_FPD, p)) begin : g_req
      localparam int R = port_rank(MASK_FPD, p);
      logic [FP_COUNT_W:0] lat;
      logic is_fp_op;
      assign lat       = fp_latency(grant_uop[p].op, grant_uop[p].func7);
      assign is_fp_op  = (grant_uop[p].op == op_t'(dis_pkg::UOP_FMA)) ||
                         (grant_uop[p].op == op_t'(dis_pkg::UOP_FMISC)) ||
                         (grant_uop[p].op == op_t'(dis_pkg::UOP_FDIV)) ||
                         (grant_uop[p].op == op_t'(dis_pkg::UOP_I2F));
      assign fp_req_valid[R]     = grant_valid[p] && grant_uop[p].dest_en && is_fp_op;
      assign fp_req_preg[R]      = grant_uop[p].dest_preg;
      assign fp_req_rob_idx[R]   = grant_uop[p].rob_idx;
      assign fp_req_rob_flag[R]  = grant_uop[p].rob_flag;
      assign fp_req_count[R]     = FP_COUNT_W'(lat - (FP_COUNT_W+1)'(1));
      assign fp_req_spec_mask[R] = {grant_rf_park[p], grant_spec_mask[p]};
      assign fp_cn_mask[R]       = {rf_cancel[p], cn_port_mask};
    end
  end

  // Per-port private countdown slots (one request per cycle each): no cross-port 5-way allocation on the FP grant path.
  // Max in-flight per port: I2F=3, FMA/FMISC=FP_FMA_LAT, FDIV(1)+FMISC(2)=3 -> FP_PORT_SLOTS private slots/port.
  // Direct per-port FPW output replaces 35->8 isu_wake_compact: ports 0..FP_REQ_UNITS-2 are strictly onehot0
  // (guaranteed by isu_wb_gate), while FP_LAST (with FDIV + FMA/FMISC) has <=2 simultaneous wakes -> 2 channels.
`ifndef SYNTHESIS
  if (FP_REQ_UNITS + 1 > FPW_CH) begin : g_fpw_chk
    $error("isu_wake_src: direct per-port FPW requires FP_REQ_UNITS + 1 <= FPW_CH");
  end
  if (MUL_DELAYED == 0 || MUL_DEPTH < 2) begin : g_mul_det_chk
    $error("isu_wake_src: T-1 pre-decoded woken_det_int requires MUL_DELAYED=1 && MUL_DEPTH>=2");
  end
`endif
  localparam int DET_FP_CH     = FP_REQ_UNITS + 1;
  logic [FPW_CH-1:0]            fpw_valid;
  logic [PRF_IDX_WIDTH-1:0]     fpw_preg [FPW_CH];
  logic [DET_FP_CH-1:0]         det_fp_early_ok, det_fp_rf_park, det_fp_rf_cn, det_fp_ok;
  logic [PRF_IDX_WIDTH-1:0]     det_fp_preg [DET_FP_CH];
`ifndef SYNTHESIS
  localparam int FP_TOT_SLOTS  = FP_REQ_UNITS * FP_PORT_SLOTS;
  logic [FP_TOT_SLOTS-1:0]      fp_slot_valid;
  logic [PRF_IDX_WIDTH-1:0]     fp_slot_preg [FP_TOT_SLOTS];
`endif

  for (genvar r = 0; r < FP_REQ_UNITS; r++) begin : g_fp_port
    logic [FP_PORT_SLOTS-1:0] p_wv, p_due, p_due_early_ok, p_due_rf_park;
    logic [PRF_IDX_WIDTH-1:0] p_wp [FP_PORT_SLOTS];
    isu_wake_iter #(.SLOTS(FP_PORT_SLOTS), .CW(FP_COUNT_W), .CN_W(FP_CN_W)) u_fp (
      .clk(clk), .rst_n(rst_n), .req_valid(fp_req_valid[r]), .req_preg(fp_req_preg[r]),
      .req_rob_idx(fp_req_rob_idx[r]), .req_rob_flag(fp_req_rob_flag[r]),
      .req_countdown(fp_req_count[r]), .req_spec_mask(fp_req_spec_mask[r]), .cn_port_mask(fp_cn_mask[r]),
      .flush_all(flush_all), .flush_br(flush_br), .flush_rob_idx(flush_rob_idx), .flush_rob_flag(flush_rob_flag),
      .wake_valid(p_wv), .wake_preg(p_wp),
      .due_mask(p_due), .due_early_ok(p_due_early_ok), .due_rf_park(p_due_rf_park));
`ifndef SYNTHESIS
    for (genvar s = 0; s < FP_PORT_SLOTS; s++) begin : g_s
      assign fp_slot_valid[r * FP_PORT_SLOTS + s] = p_wv[s];
      assign fp_slot_preg[r * FP_PORT_SLOTS + s]  = p_wp[s];
    end
`endif
    if (r < FP_REQ_UNITS - 1) begin : g_fpw_1
      assign fpw_valid[r] = |p_wv;
      ttg_onehot_mux #(.N(FP_PORT_SLOTS), .W(PRF_IDX_WIDTH)) u_fpw_mux (
        .sel(p_wv), .data(p_wp), .out(fpw_preg[r]));
      // T-1 compacted lookahead (pure-FF p_due -> preg mux; late rf_cancel kept out of address path)
      ttg_onehot_mux #(.N(FP_PORT_SLOTS), .W(PRF_IDX_WIDTH)) u_due_mux (
        .sel(p_due), .data(p_wp), .out(det_fp_preg[r]));
      assign det_fp_early_ok[r] = |p_due_early_ok;
      assign det_fp_rf_park[r]  = |(p_due & p_due_rf_park);
      assign det_fp_rf_cn[r]    = fp_cn_mask[r][FP_CN_W-1];
`ifndef SYNTHESIS
      always_ff @(posedge clk) if (rst_n) begin
        assert ($onehot0(p_wv))
          else $error("[isu_wake_src] FP port %0d had multiple simultaneous wakes: %b", r, p_wv);
        assert ($onehot0(p_due))
          else $error("[isu_wake_src] FP port %0d had multiple simultaneous due slots: %b", r, p_due);
        for (int s = 0; s < FP_PORT_SLOTS; s++) begin
          if (p_wv[s])
            assert (p_wp[s] >= PRF_IDX_WIDTH'(FP_TAG_BASE))
              else $error("[isu_wake_src] non-last FP port %0d slot %0d woke int preg %0d", r, s, p_wp[s]);
        end
      end
`endif
    end else begin : g_fpw_2
      logic [FP_PORT_SLOTS-1:0] last_pick [2];
      logic [1:0]               last_v;
      logic [FP_PORT_SLOTS-1:0] due_pick [2];
      /* verilator lint_off UNUSEDSIGNAL */  // waiver: due_pick_v superseded by per-slot due_early_ok mask
      logic [1:0]               due_pick_v;
      /* verilator lint_on UNUSEDSIGNAL */
      ttg_pick_k #(.N(FP_PORT_SLOTS), .K(2)) u_fpw_pick (
        .req(p_wv), .pick_oh(last_pick), .valid(last_v));
      ttg_pick_k #(.N(FP_PORT_SLOTS), .K(2)) u_due_pick (
        .req(p_due), .pick_oh(due_pick), .valid(due_pick_v));
      for (genvar k = 0; k < 2; k++) begin : g_k
        assign fpw_valid[r + k] = last_v[k];
        ttg_onehot_mux #(.N(FP_PORT_SLOTS), .W(PRF_IDX_WIDTH)) u_fpw_mux (
          .sel(last_pick[k]), .data(p_wp), .out(fpw_preg[r + k]));
        ttg_onehot_mux #(.N(FP_PORT_SLOTS), .W(PRF_IDX_WIDTH)) u_due_mux (
          .sel(due_pick[k]), .data(p_wp), .out(det_fp_preg[r + k]));
        assign det_fp_early_ok[r + k] = |(due_pick[k] & p_due_early_ok);
        assign det_fp_rf_park[r + k]  = |(due_pick[k] & p_due_rf_park);
        assign det_fp_rf_cn[r + k]    = fp_cn_mask[r][FP_CN_W-1];
      end
`ifndef SYNTHESIS
      always_ff @(posedge clk) if (rst_n) begin
        assert ($countones(p_wv) <= 2)
          else $error("[isu_wake_src] FP_LAST port %0d had >2 simultaneous wakes: %b", r, p_wv);
        assert ($countones(p_due) <= 2)
          else $error("[isu_wake_src] FP_LAST port %0d had >2 simultaneous due slots: %b", r, p_due);
      end
`endif
    end
  end

  for (genvar c = 0; c < DET_FP_CH; c++) begin : g_det_fp_ok
    assign det_fp_ok[c] = det_fp_early_ok[c] && !(det_fp_rf_park[c] && det_fp_rf_cn[c]);
  end

  for (genvar c = FP_REQ_UNITS + 1; c < FPW_CH; c++) begin : g_fpw_tie
    assign fpw_valid[c] = 1'b0;
    assign fpw_preg[c]  = '0;
  end

  for (genvar c = 0; c < FPW_CH; c++) begin : g_ch
    assign wake_valid[FP_WAKE_BASE + c] = fpw_valid[c];
    assign wake_preg[FP_WAKE_BASE + c]  = fpw_preg[c];
  end

  // ---- delayed structures ----
  localparam int INT_W = $clog2(PRF_NUM);
  logic [MUL_UNITS-1:0]     mul_wake_valid, mul_wake_lane, mul_req_lane;
  logic [PRF_IDX_WIDTH-1:0] mul_wake_preg [MUL_UNITS];
  logic [MUL_UNITS-1:0]     mul_due_early_ok, mul_due_rf_hit;
  logic [PRF_IDX_WIDTH-1:0] mul_due_preg [MUL_UNITS];
  for (genvar r = 0; r < MUL_UNITS; r++) begin : g_mlane
    assign mul_req_lane[r] = 1'(r);
  end

  isu_wake_mul #(.SLOTS(MUL_UNITS), .NREQ(MUL_UNITS), .CN_W(MUL_CN_W)) u_mul (
    .clk(clk), .rst_n(rst_n), .req_valid(mul_req_valid), .req_preg(mul_req_preg),
    .req_rob_idx(mul_req_rob_idx), .req_rob_flag(mul_req_rob_flag),
    .req_lane(mul_req_lane), .req_spec_mask(mul_req_spec_mask), .cn_port_mask(mul_cn_mask),
    .flush_all(flush_all), .flush_br(flush_br), .flush_rob_idx(flush_rob_idx), .flush_rob_flag(flush_rob_flag),
    .wake_valid(mul_wake_valid), .wake_preg(mul_wake_preg), .wake_lane(mul_wake_lane),
    .due_early_ok(mul_due_early_ok), .due_rf_hit(mul_due_rf_hit), .due_preg(mul_due_preg));

  for (genvar k = 0; k < MUL_UNITS; k++) begin : g_mul_out
    assign wake_valid[MUL_WAKE_BASE + k] = mul_wake_valid[k];
    assign wake_preg[MUL_WAKE_BASE + k]  = mul_wake_preg[k];
  end
  // Single variable-latency DIV on Port 1: woken dynamically by EXU one cycle before completion
  assign wake_valid[DIV_WAKE_BASE] = exe_div_wake_valid;
  assign wake_preg[DIV_WAKE_BASE]  = exe_div_wake_preg;

  // ---- T-1 pre-decoded registered delayed wakeup bitmaps (Cut 2, strictly 0-cycle) ----
  // Pure-FF 3-way factored address decode (d0 & d12) runs from t=0; late rf_cancel-dependent due_ok
  // enters only at the final 2-input AND + balanced root OR before the register D pin.
  localparam int DW0 = PRF_IDX_WIDTH / 3;
  localparam int DW1 = (PRF_IDX_WIDTH - DW0) / 2;
  localparam int DW2 = PRF_IDX_WIDTH - DW0 - DW1;
  localparam int DN0 = 1 << DW0;
  localparam int DN1 = 1 << DW1;

  // FP deterministic bitmap: DET_FP_CH (6) -> FPRF_NUM (160)
  localparam int FP_HI_MIN  = FP_TAG_BASE >> (DW0 + DW1);
  localparam int FP_HI_MAX  = (FP_TAG_BASE + FPRF_NUM - 1) >> (DW0 + DW1);
  localparam int FP_N2_USED = FP_HI_MAX - FP_HI_MIN + 1;
  localparam int FP_N12     = DN1 * FP_N2_USED;

  logic [DET_FP_CH-1:0][DN0-1:0]        fp_d0;
  logic [DET_FP_CH-1:0][DN1-1:0]        fp_d1;
  logic [DET_FP_CH-1:0][FP_N2_USED-1:0] fp_d2;
  logic [DET_FP_CH-1:0][FP_N12-1:0]     fp_d12;
  logic [FPRF_NUM-1:0]                  woken_det_fp_d, woken_det_fp_q;

  for (genvar c = 0; c < DET_FP_CH; c++) begin : g_dfp_dec
    for (genvar j = 0; j < DN0; j++) begin : g_d0
      assign fp_d0[c][j] = (det_fp_preg[c][DW0-1:0] == DW0'(j));
    end
    for (genvar j = 0; j < DN1; j++) begin : g_d1
      assign fp_d1[c][j] = (det_fp_preg[c][DW0 +: DW1] == DW1'(j));
    end
    for (genvar h = 0; h < FP_N2_USED; h++) begin : g_d2
      assign fp_d2[c][h] = (det_fp_preg[c][DW0+DW1 +: DW2] == DW2'(FP_HI_MIN + h));
    end
    for (genvar h = 0; h < FP_N2_USED; h++) begin : g_d12_h
      for (genvar j = 0; j < DN1; j++) begin : g_d12_j
        assign fp_d12[c][h * DN1 + j] = fp_d1[c][j] & fp_d2[c][h];
      end
    end
  end
  for (genvar t = 0; t < FPRF_NUM; t++) begin : g_dfp_tag
    localparam logic [PRF_IDX_WIDTH-1:0] TAG_IDX = PRF_IDX_WIDTH'(FP_TAG_BASE + t);
    localparam int P0  = int'(TAG_IDX[DW0-1:0]);
    localparam int P1  = int'(TAG_IDX[DW0 +: DW1]);
    localparam int P2  = int'(TAG_IDX[DW0+DW1 +: DW2]) - FP_HI_MIN;
    localparam int P12 = P2 * DN1 + P1;
    logic [DET_FP_CH-1:0] tag_eq, hit;
    for (genvar c = 0; c < DET_FP_CH; c++) begin : g_h
      assign tag_eq[c] = fp_d0[c][P0] & fp_d12[c][P12];
      assign hit[c]    = det_fp_ok[c] & tag_eq[c];
    end
    if (DET_FP_CH == 6) begin : g_or6
      // Channels [0..1] are INT1 I2F ports (late INT rf_cancel[2..3]): place directly at root OR
      assign woken_det_fp_d[t] = ((hit[2] | hit[3]) | (hit[4] | hit[5])) | (hit[0] | hit[1]);
    end else begin : g_orn
      assign woken_det_fp_d[t] = |hit;
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) woken_det_fp_q <= '0;
    else        woken_det_fp_q <= woken_det_fp_d;
  end
  assign woken_det_fp = woken_det_fp_q;

  // INT deterministic bitmap: MUL_UNITS (2) + FP_LAST (2) = 4 -> PRF_NUM (256)
  localparam int DET_INT_CH  = MUL_UNITS + 2;
  localparam int INT_HI_MIN  = 0;
  localparam int INT_HI_MAX  = (PRF_NUM - 1) >> (DW0 + DW1);
  localparam int INT_N2_USED = INT_HI_MAX - INT_HI_MIN + 1;
  localparam int INT_N12     = DN1 * INT_N2_USED;

  logic [DET_INT_CH-1:0]                 det_int_ok;
  logic [PRF_IDX_WIDTH-1:0]              det_int_preg [DET_INT_CH];
  logic [DET_INT_CH-1:0][DN0-1:0]        int_d0;
  logic [DET_INT_CH-1:0][DN1-1:0]        int_d1;
  logic [DET_INT_CH-1:0][INT_N2_USED-1:0] int_d2;
  logic [DET_INT_CH-1:0][INT_N12-1:0]    int_d12;
  logic [PRF_NUM-1:0]                    woken_det_int_d, woken_det_int_q;

  for (genvar k = 0; k < MUL_UNITS; k++) begin : g_di_mul
    assign det_int_ok[k]   = mul_due_early_ok[k] && !mul_due_rf_hit[k];
    assign det_int_preg[k] = mul_due_preg[k];
  end
  for (genvar k = 0; k < 2; k++) begin : g_di_fpl
    assign det_int_ok[MUL_UNITS + k]   = det_fp_ok[FP_REQ_UNITS - 1 + k];
    assign det_int_preg[MUL_UNITS + k] = det_fp_preg[FP_REQ_UNITS - 1 + k];
  end
  for (genvar c = 0; c < DET_INT_CH; c++) begin : g_dint_dec
    for (genvar j = 0; j < DN0; j++) begin : g_d0
      assign int_d0[c][j] = (det_int_preg[c][DW0-1:0] == DW0'(j));
    end
    for (genvar j = 0; j < DN1; j++) begin : g_d1
      assign int_d1[c][j] = (det_int_preg[c][DW0 +: DW1] == DW1'(j));
    end
    for (genvar h = 0; h < INT_N2_USED; h++) begin : g_d2
      assign int_d2[c][h] = (det_int_preg[c][DW0+DW1 +: DW2] == DW2'(INT_HI_MIN + h));
    end
    for (genvar h = 0; h < INT_N2_USED; h++) begin : g_d12_h
      for (genvar j = 0; j < DN1; j++) begin : g_d12_j
        assign int_d12[c][h * DN1 + j] = int_d1[c][j] & int_d2[c][h];
      end
    end
  end
  for (genvar t = 0; t < PRF_NUM; t++) begin : g_dint_tag
    localparam logic [PRF_IDX_WIDTH-1:0] TAG_IDX = PRF_IDX_WIDTH'(t);
    localparam int P0  = int'(TAG_IDX[DW0-1:0]);
    localparam int P1  = int'(TAG_IDX[DW0 +: DW1]);
    localparam int P2  = int'(TAG_IDX[DW0+DW1 +: DW2]) - INT_HI_MIN;
    localparam int P12 = P2 * DN1 + P1;
    logic [DET_INT_CH-1:0] tag_eq, hit;
    for (genvar c = 0; c < DET_INT_CH; c++) begin : g_h
      assign tag_eq[c] = int_d0[c][P0] & int_d12[c][P12];
      assign hit[c]    = det_int_ok[c] & tag_eq[c];
    end
    if (DET_INT_CH == 4) begin : g_or4
      assign woken_det_int_d[t] = (hit[0] | hit[1]) | (hit[2] | hit[3]);
    end else begin : g_orn
      assign woken_det_int_d[t] = |hit;
    end
  end
  always_ff @(posedge clk) begin
    if (!rst_n) woken_det_int_q <= '0;
    else        woken_det_int_q <= woken_det_int_d;
  end
  assign woken_det_int = woken_det_int_q;

`ifndef SYNTHESIS
  localparam int FP_IDX_W = $clog2(FPRF_NUM);
  logic [FPRF_NUM-1:0] exp_det_fp;
  logic [PRF_NUM-1:0]  exp_det_int;
  always_comb begin
    exp_det_fp  = '0;
    exp_det_int = '0;
    for (int s = 0; s < FP_TOT_SLOTS; s++) begin
      if (fp_slot_valid[s]) begin
        if (fp_slot_preg[s] >= PRF_IDX_WIDTH'(FP_TAG_BASE) &&
            fp_slot_preg[s] < PRF_IDX_WIDTH'(FP_TAG_BASE + FPRF_NUM))
          exp_det_fp[FP_IDX_W'(int'(fp_slot_preg[s]) - FP_TAG_BASE)] = 1'b1;
        if (fp_slot_preg[s] < PRF_IDX_WIDTH'(PRF_NUM))
          exp_det_int[fp_slot_preg[s][INT_W-1:0]] = 1'b1;
      end
    end
    for (int k = 0; k < MUL_UNITS; k++) begin
      if (mul_wake_valid[k] && (mul_wake_preg[k] < PRF_IDX_WIDTH'(PRF_NUM)))
        exp_det_int[mul_wake_preg[k][INT_W-1:0]] = 1'b1;
    end
  end
  always_ff @(posedge clk) if (rst_n) begin
    assert (woken_det_fp_q == exp_det_fp)
      else $error("[isu_wake_src] woken_det_fp_q mismatch: got=%h exp=%h", woken_det_fp_q, exp_det_fp);
    assert (woken_det_int_q == exp_det_int)
      else $error("[isu_wake_src] woken_det_int_q mismatch: got=%h exp=%h", woken_det_int_q, exp_det_int);
  end
`endif

  // Map MUL (ports 0, 2) delayed wake-ups onto ALU write-back lanes; DIV reads wb_result_q in RR (no slow EXU bypass)
  always_comb begin
    slow_exu_valid = '0;
    for (int l = 0; l < ALU_NUM; l++) slow_exu_preg[l] = '0;
    for (int k = 0; k < MUL_UNITS; k++) if (mul_wake_valid[k]) begin
      if (!mul_wake_lane[k]) begin
        slow_exu_valid[0] = 1'b1;
        slow_exu_preg[0]  = mul_wake_preg[k][INT_W-1:0];
      end else begin
        slow_exu_valid[2] = 1'b1;
        slow_exu_preg[2]  = mul_wake_preg[k][INT_W-1:0];
      end
    end
  end

endmodule

`default_nettype wire
