// Ref: back-end/Dispatch.cpp  Dispatch::busy_table / busy_table_1 (comb_fire, seq)
`default_nettype none

// Per-physical-register busy bit split into INT (256 tags, 8-bit index) and FP (160 tags, 8-bit index)
// domains (OPT-D3b):
//   - INT domain receives all 35 wake channels (MUL/DIV/ALU skip domain check), 8 set channels, cancel_int.
//   - FP domain receives only 26 wake channels (drops 9 INT-only MUL/DIV/ALU channels), 8 set channels,
//     and cancel_fp (4 early LSU cancel channels only, isolating 0.64ns ALU iss_awake_cancel).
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

  // ---- INT domain: 256 tags, 3-way factored pre-decode (3 + 3 + 2: 8 + 8 + 4) ----
  localparam int IW0 = 3;
  localparam int IW1 = 3;
  localparam int IW2 = INT_IDX_W - IW0 - IW1;  // 2
  localparam int IN0 = 1 << IW0;
  localparam int IN1 = 1 << IW1;
  localparam int IN2 = 1 << IW2;

  logic [PRF_NUM-1:0] busy_int_d, wake_clear_int, dest_set_int;
  logic [NUM_WAKE-1:0][IN0-1:0]  wki_d0;
  logic [NUM_WAKE-1:0][IN1-1:0]  wki_d1;
  logic [NUM_WAKE-1:0][IN2-1:0]  wki_d2;
  logic [NUM_SLOTS-1:0][IN0-1:0] sti_d0;
  logic [NUM_SLOTS-1:0][IN1-1:0] sti_d1;
  logic [NUM_SLOTS-1:0][IN2-1:0] sti_d2;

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
  end

  for (genvar p = 0; p < PRF_NUM; p++) begin : g_tag_int
    localparam logic [INT_IDX_W-1:0] P_IDX = INT_IDX_W'(p);
    localparam int P0 = int'(P_IDX[IW0-1:0]);
    localparam int P1 = int'(P_IDX[IW0 +: IW1]);
    localparam int P2 = int'(P_IDX[IW0+IW1 +: IW2]);

    logic [NUM_WAKE-1:0]  wk_hit;
    logic [NUM_SLOTS-1:0] st_hit;
    for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wk
      assign wk_hit[w] = wki_d0[w][P0] & wki_d1[w][P1] & wki_d2[w][P2];
    end
    for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
      assign st_hit[i] = sti_d0[i][P0] & sti_d1[i][P1] & sti_d2[i][P2];
    end
    assign wake_clear_int[p] = |wk_hit;
    assign dest_set_int[p]   = |st_hit;
  end

  assign busy_int_d = dest_set_int | ((busy_int_q | cancel_int) & ~wake_clear_int);

  // ---- FP domain: 3-way factored pre-decode (160 tags -> 3 + 3 + 2: 8 + 8 + 3) ----
  localparam int FW0      = 3;
  localparam int FW1      = (FP_IDX_W >= 8) ? 3 : 2;
  localparam int FW2      = FP_IDX_W - FW0 - FW1;  // 2 for FP_IDX_W=8
  localparam int FN0      = 1 << FW0;
  localparam int FN1      = 1 << FW1;
  localparam int FN2_USED = ((FPRF_NUM - 1) >> (FW0 + FW1)) + 1;  // 3 for FPRF_NUM=160

  logic [FPRF_NUM-1:0] busy_fp_d, wake_clear_fp, dest_set_fp;
  logic [NUM_WAKE_FP-1:0][FN0-1:0]      wkf_d0;
  logic [NUM_WAKE_FP-1:0][FN1-1:0]      wkf_d1;
  logic [NUM_WAKE_FP-1:0][FN2_USED-1:0] wkf_d2;
  logic [NUM_SLOTS-1:0][FN0-1:0]        stf_d0;
  logic [NUM_SLOTS-1:0][FN1-1:0]        stf_d1;
  logic [NUM_SLOTS-1:0][FN2_USED-1:0]   stf_d2;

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
  end

  for (genvar p = 0; p < FPRF_NUM; p++) begin : g_tag_fp
    localparam logic [FP_IDX_W-1:0] P_IDX = FP_IDX_W'(p);
    localparam int P0 = int'(P_IDX[FW0-1:0]);
    localparam int P1 = int'(P_IDX[FW0 +: FW1]);
    localparam int P2 = int'(P_IDX[FW0+FW1 +: FW2]);

    logic [NUM_WAKE_FP-1:0] wk_hit;
    logic [NUM_SLOTS-1:0]   st_hit;
    for (genvar w = 0; w < NUM_WAKE_FP; w++) begin : g_wk
      assign wk_hit[w] = wkf_d0[w][P0] & wkf_d1[w][P1] & wkf_d2[w][P2];
    end
    for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
      assign st_hit[i] = stf_d0[i][P0] & stf_d1[i][P1] & stf_d2[i][P2];
    end
    assign wake_clear_fp[p] = |wk_hit;
    assign dest_set_fp[p]   = |st_hit;
  end

  assign busy_fp_d = dest_set_fp | ((busy_fp_q | cancel_fp) & ~wake_clear_fp);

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
