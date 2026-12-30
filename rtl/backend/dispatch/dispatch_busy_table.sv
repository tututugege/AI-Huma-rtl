// Ref: back-end/Dispatch.cpp  Dispatch::busy_table / busy_table_1 (comb_fire, seq)
`default_nettype none

// Per-physical-register busy bit split into INT (256 tags, 8-bit index) and FP (160 tags, 8-bit index)
// domains (OPT-D3b + EXP-121 FPRF=160 + Wave 8 W8-D):
//   - INT domain receives all 35 wake channels (MUL/DIV/ALU skip domain check), 8 set channels, cancel_int.
//   - FP domain receives only 26 wake channels (drops 9 INT-only MUL/DIV/ALU channels), 8 set channels,
//     and cancel_fp (4 early LSU cancel channels only, isolating 0.64ns ALU iss_awake_cancel).
//   - W8-D: Pre-factors d12 = d1 & d2 per wake channel (single 2-input AND per tag) and replaces flat
//     |wk_hit with explicit arrival-grouped balanced 4-ary OR trees (early/mid/lsu_l2/alu_late) so synthesis
//     builds <=5 levels instead of a 22-level RVT daisy chain.
// Set wins over clear (the C++ clears first, then sets).
module dispatch_busy_table
  import ttg_cfg_pkg::*;
  import dis_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [PRF_NUM-1:0]       cancel_int,
  input  logic [FPRF_NUM-1:0]      cancel_fp,
  input  logic [NUM_WAKE-1:0]      wk_int_valid,
  input  logic [INT_IDX_W-1:0]     wk_int_preg  [NUM_WAKE],
  input  logic [NUM_WAKE_FP-1:0]   wk_fp_valid,
  input  logic [FP_IDX_W-1:0]      wk_fp_preg   [NUM_WAKE_FP],
  input  logic [NUM_SLOTS-1:0]     set_int_valid,
  input  logic [INT_IDX_W-1:0]     set_int_preg [NUM_SLOTS],
  input  logic [NUM_SLOTS-1:0]     set_fp_valid,
  input  logic [FP_IDX_W-1:0]      set_fp_preg  [NUM_SLOTS],
  output logic [PRF_NUM-1:0]       busy_int_q,
  output logic [FPRF_NUM-1:0]      busy_fp_q
);

  // ---- INT domain: 256 tags, 3-way factored pre-decode (3 + 3 + 2: 8 + 32 shared d12) ----
  localparam int IW0  = 3;
  localparam int IW1  = 3;
  localparam int IW2  = INT_IDX_W - IW0 - IW1;  // 2
  localparam int IN0  = 1 << IW0;
  localparam int IN1  = 1 << IW1;
  localparam int IN2  = 1 << IW2;
  localparam int IN12 = IN1 * IN2;              // 32

  logic [PRF_NUM-1:0] busy_int_d, dest_set_int;
  logic [NUM_WAKE-1:0][IN0-1:0]   wki_d0;
  logic [NUM_WAKE-1:0][IN1-1:0]   wki_d1;
  logic [NUM_WAKE-1:0][IN2-1:0]   wki_d2;
  logic [NUM_WAKE-1:0][IN12-1:0]  wki_d12;
  logic [NUM_SLOTS-1:0][IN0-1:0]  sti_d0;
  logic [NUM_SLOTS-1:0][IN1-1:0]  sti_d1;
  logic [NUM_SLOTS-1:0][IN2-1:0]  sti_d2;
  logic [NUM_SLOTS-1:0][IN12-1:0] sti_d12;

  for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wki_dec
    for (genvar j = 0; j < IN0; j++) begin : g_d0
      assign wki_d0[w][j] = wk_int_valid[w] & (wk_int_preg[w][IW0-1:0] == IW0'(j));
    end
    for (genvar j = 0; j < IN1; j++) begin : g_d1
      assign wki_d1[w][j] = (wk_int_preg[w][IW0 +: IW1] == IW1'(j));
    end
    for (genvar j = 0; j < IN2; j++) begin : g_d2
      assign wki_d2[w][j] = (wk_int_preg[w][IW0+IW1 +: IW2] == IW2'(j));
    end
    for (genvar k = 0; k < IN2; k++) begin : g_d12_k
      for (genvar j = 0; j < IN1; j++) begin : g_d12_j
        assign wki_d12[w][k * IN1 + j] = wki_d1[w][j] & wki_d2[w][k];
      end
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_sti_dec
    for (genvar j = 0; j < IN0; j++) begin : g_d0
      assign sti_d0[i][j] = set_int_valid[i] & (set_int_preg[i][IW0-1:0] == IW0'(j));
    end
    for (genvar j = 0; j < IN1; j++) begin : g_d1
      assign sti_d1[i][j] = (set_int_preg[i][IW0 +: IW1] == IW1'(j));
    end
    for (genvar j = 0; j < IN2; j++) begin : g_d2
      assign sti_d2[i][j] = (set_int_preg[i][IW0+IW1 +: IW2] == IW2'(j));
    end
    for (genvar k = 0; k < IN2; k++) begin : g_d12_k
      for (genvar j = 0; j < IN1; j++) begin : g_d12_j
        assign sti_d12[i][k * IN1 + j] = sti_d1[i][j] & sti_d2[i][k];
      end
    end
  end

  for (genvar p = 0; p < PRF_NUM; p++) begin : g_tag_int
    localparam logic [INT_IDX_W-1:0] P_IDX = INT_IDX_W'(p);
    localparam int P0  = int'(P_IDX[IW0-1:0]);
    localparam int P1  = int'(P_IDX[IW0 +: IW1]);
    localparam int P2  = int'(P_IDX[IW0+IW1 +: IW2]);
    localparam int P12 = P2 * IN1 + P1;

    logic [NUM_WAKE-1:0]  wk_hit;
    logic [NUM_SLOTS-1:0] st_hit;
    for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wk
      assign wk_hit[w] = wki_d0[w][P0] & wki_d12[w][P12];
    end
    for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
      assign st_hit[i] = sti_d0[i][P0] & sti_d12[i][P12];
    end

    // Balanced 2-level 4-ary set reduction (8 slots)
    if (NUM_SLOTS == 8) begin : g_st8
      logic st_lo, st_hi;
      assign st_lo           = (st_hit[0] | st_hit[1]) | (st_hit[2] | st_hit[3]);
      assign st_hi           = (st_hit[4] | st_hit[5]) | (st_hit[6] | st_hit[7]);
      assign dest_set_int[p] = st_lo | st_hi;
    end else begin : g_st_gen
      assign dest_set_int[p] = |st_hit;
    end

    // W8-D: Explicit arrival-grouped balanced 4-ary OR tree (early/mid/lsu_l2/alu_late).
    // Channel map for NUM_WAKE=35:
    //   [0..3] PRF LD, [4..5] MUL, [6] DIV, [7..12] FAST ALU (late), [13..20] FPW,
    //   [21..24] LSU L1, [25..28] LSU L3, [29..32] LSU L2 (late), [33..34] LSU WBP.
    if ((NUM_WAKE == 35) && (WAKE_FAST_BASE == 7) && (WAKE_FP_BASE == 13) &&
        (MAX_WAKEUP_PORTS == 21) && (LSU_LDU_COUNT == 4)) begin : g_wk_int35
      // Wave 12 P1-6: keep only inverting arrival-isolation roots (early/mid vs LSU L2 vs late FAST ALU)
      // so DC freely packs leaf wki_d0&wki_d12 reductions into AOI/OAI/NAND/NOR trees (-3,168 dont_touch nets).
      logic e0, e1, e2, e3, wk_early;
      logic m0, m1, m2, wk_mid;
      (* dont_touch = "true" *) logic wk_em_n;
      (* dont_touch = "true" *) logic busy_hold_pre;
      logic wk_l2_n, wk_alu_lo_n, wk_alu_hi_n;

      assign e0 = (wk_hit[4]  | wk_hit[5])  | (wk_hit[19] | wk_hit[20]);
      assign e1 = (wk_hit[13] | wk_hit[14]) | (wk_hit[15] | wk_hit[16]);
      assign e2 = (wk_hit[0]  | wk_hit[1])  | (wk_hit[2]  | wk_hit[3]);
      assign e3 = (wk_hit[6]  | wk_hit[17]) | wk_hit[18];
      assign wk_early = (e0 | e1) | (e2 | e3);

      assign m0 = (wk_hit[25] | wk_hit[26]) | (wk_hit[27] | wk_hit[28]);
      assign m1 = (wk_hit[33] | wk_hit[34]) | (wk_hit[21] | wk_hit[22]);
      assign m2 =  wk_hit[23] | wk_hit[24];
      assign wk_mid = (m0 | m1) | m2;

      assign wk_em_n = ~(wk_early | wk_mid);
      assign wk_l2_n = ~((wk_hit[29] | wk_hit[30]) | (wk_hit[31] | wk_hit[32]));

      // Late FAST ALU channels [7..12] enter directly via 3-input NORs into final hold AND3
      assign wk_alu_lo_n   = ~(wk_hit[7]  | wk_hit[8]  | wk_hit[9]);
      assign wk_alu_hi_n   = ~(wk_hit[10] | wk_hit[11] | wk_hit[12]);
      assign busy_hold_pre = (busy_int_q[p] | cancel_int[p]) & wk_em_n & wk_l2_n;
      assign busy_int_d[p] = dest_set_int[p] | (busy_hold_pre & wk_alu_lo_n & wk_alu_hi_n);
    end else begin : g_wk_int_gen
      assign busy_int_d[p] = dest_set_int[p] | ((busy_int_q[p] | cancel_int[p]) & ~(|wk_hit));
    end
  end

  // ---- FP domain: 160 tags, 3-way factored pre-decode (3 + 3 + 2: 8 + 24 shared d12) ----
  localparam int FW0      = 3;
  localparam int FW1      = (FP_IDX_W >= 8) ? 3 : 2;
  localparam int FW2      = FP_IDX_W - FW0 - FW1;  // 2 for FP_IDX_W=8
  localparam int FN0      = 1 << FW0;
  localparam int FN1      = 1 << FW1;
  localparam int FN2_USED = ((FPRF_NUM - 1) >> (FW0 + FW1)) + 1;  // 3 for FPRF_NUM=160
  localparam int FN12     = FN1 * FN2_USED;                        // 24 for FPRF_NUM=160

  logic [FPRF_NUM-1:0] busy_fp_d, dest_set_fp;
  logic [NUM_WAKE_FP-1:0][FN0-1:0]      wkf_d0;
  logic [NUM_WAKE_FP-1:0][FN1-1:0]      wkf_d1;
  logic [NUM_WAKE_FP-1:0][FN2_USED-1:0] wkf_d2;
  logic [NUM_WAKE_FP-1:0][FN12-1:0]     wkf_d12;
  logic [NUM_SLOTS-1:0][FN0-1:0]        stf_d0;
  logic [NUM_SLOTS-1:0][FN1-1:0]        stf_d1;
  logic [NUM_SLOTS-1:0][FN2_USED-1:0]   stf_d2;
  logic [NUM_SLOTS-1:0][FN12-1:0]       stf_d12;

  for (genvar w = 0; w < NUM_WAKE_FP; w++) begin : g_wkf_dec
    for (genvar j = 0; j < FN0; j++) begin : g_d0
      assign wkf_d0[w][j] = wk_fp_valid[w] & (wk_fp_preg[w][FW0-1:0] == FW0'(j));
    end
    for (genvar j = 0; j < FN1; j++) begin : g_d1
      assign wkf_d1[w][j] = (wk_fp_preg[w][FW0 +: FW1] == FW1'(j));
    end
    for (genvar j = 0; j < FN2_USED; j++) begin : g_d2
      assign wkf_d2[w][j] = (wk_fp_preg[w][FW0+FW1 +: FW2] == FW2'(j));
    end
    for (genvar k = 0; k < FN2_USED; k++) begin : g_d12_k
      for (genvar j = 0; j < FN1; j++) begin : g_d12_j
        assign wkf_d12[w][k * FN1 + j] = wkf_d1[w][j] & wkf_d2[w][k];
      end
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_stf_dec
    for (genvar j = 0; j < FN0; j++) begin : g_d0
      assign stf_d0[i][j] = set_fp_valid[i] & (set_fp_preg[i][FW0-1:0] == FW0'(j));
    end
    for (genvar j = 0; j < FN1; j++) begin : g_d1
      assign stf_d1[i][j] = (set_fp_preg[i][FW0 +: FW1] == FW1'(j));
    end
    for (genvar j = 0; j < FN2_USED; j++) begin : g_d2
      assign stf_d2[i][j] = (set_fp_preg[i][FW0+FW1 +: FW2] == FW2'(j));
    end
    for (genvar k = 0; k < FN2_USED; k++) begin : g_d12_k
      for (genvar j = 0; j < FN1; j++) begin : g_d12_j
        assign stf_d12[i][k * FN1 + j] = stf_d1[i][j] & stf_d2[i][k];
      end
    end
  end

  for (genvar p = 0; p < FPRF_NUM; p++) begin : g_tag_fp
    localparam logic [FP_IDX_W-1:0] P_IDX = FP_IDX_W'(p);
    localparam int P0  = int'(P_IDX[FW0-1:0]);
    localparam int P1  = int'(P_IDX[FW0 +: FW1]);
    localparam int P2  = int'(P_IDX[FW0+FW1 +: FW2]);
    localparam int P12 = P2 * FN1 + P1;

    logic [NUM_WAKE_FP-1:0] wk_hit;
    logic [NUM_SLOTS-1:0]   st_hit;
    for (genvar w = 0; w < NUM_WAKE_FP; w++) begin : g_wk
      assign wk_hit[w] = wkf_d0[w][P0] & wkf_d12[w][P12];
    end
    for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
      assign st_hit[i] = stf_d0[i][P0] & stf_d12[i][P12];
    end

    if (NUM_SLOTS == 8) begin : g_st8
      logic st_lo, st_hi;
      assign st_lo          = (st_hit[0] | st_hit[1]) | (st_hit[2] | st_hit[3]);
      assign st_hi          = (st_hit[4] | st_hit[5]) | (st_hit[6] | st_hit[7]);
      assign dest_set_fp[p] = st_lo | st_hi;
    end else begin : g_st_gen
      assign dest_set_fp[p] = |st_hit;
    end

    // W8-D: Balanced 4-ary arrival-grouped OR tree for FP (NUM_WAKE_FP=26):
    //   [0..3] PRF LD, [4..11] FPW, [12..15] LSU L1, [16..19] LSU L3, [20..23] LSU L2 (late), [24..25] LSU WBP.
    if ((NUM_WAKE_FP == 26) && (LSU_LOAD_WB_WIDTH == 4) && (FPW_CH == 8) && (LSU_LDU_COUNT == 4)) begin : g_wk_fp26
      // Wave 12 P1-6: single inverting arrival-isolation root separating early/mid from late LSU L2
      logic fe0, fe1, fe2, fe3, wk_fp_early;
      logic fm0, fm1, wk_fp_mid;
      (* dont_touch = "true" *) logic wk_fp_em_n;
      logic wk_fp_l2_n, busy_fp_pre;

      assign fe0 = (wk_hit[0]  | wk_hit[1])  | (wk_hit[2]  | wk_hit[3]);
      assign fe1 = (wk_hit[4]  | wk_hit[5])  | (wk_hit[6]  | wk_hit[7]);
      assign fe2 = (wk_hit[8]  | wk_hit[9])  | (wk_hit[10] | wk_hit[11]);
      assign fe3 = (wk_hit[16] | wk_hit[17]) | (wk_hit[18] | wk_hit[19]);
      assign wk_fp_early = (fe0 | fe1) | (fe2 | fe3);

      assign fm0 = (wk_hit[24] | wk_hit[25]) | (wk_hit[12] | wk_hit[13]);
      assign fm1 =  wk_hit[14] | wk_hit[15];
      assign wk_fp_mid = fm0 | fm1;

      assign wk_fp_em_n   = ~(wk_fp_early | wk_fp_mid);
      assign wk_fp_l2_n   = ~((wk_hit[20] | wk_hit[21]) | (wk_hit[22] | wk_hit[23]));
      assign busy_fp_pre  = (busy_fp_q[p] | cancel_fp[p]) & wk_fp_em_n;
      assign busy_fp_d[p] = dest_set_fp[p] | (busy_fp_pre & wk_fp_l2_n);
    end else begin : g_wk_fp_gen
      assign busy_fp_d[p] = dest_set_fp[p] | ((busy_fp_q[p] | cancel_fp[p]) & ~(|wk_hit));
    end
  end

  // Ref: Dispatch::seq
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      busy_int_q <= '0;
      busy_fp_q  <= '0;
    end else begin
      busy_int_q <= busy_int_d;
      busy_fp_q  <= busy_fp_d;
    end
  end

endmodule

`default_nettype wire
