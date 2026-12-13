// Ref: back-end/Dispatch.cpp  Dispatch::busy_table / busy_table_1 (comb_fire, seq)
`default_nettype none

// Per-physical-register busy bit. A register becomes busy when its producer dispatches and is
// released by the wakeup broadcasts. Set wins over clear (the C++ clears first, then sets).
module ref_dispatch_busy_table
  import ttg_cfg_pkg::*;
  import ref_dis_pkg::*;
(
  input  logic                     clk,
  input  logic                     rst_n,
  input  logic [TAG_NUM-1:0]       cancel_v,    // wake-up of the previous cycle was wrong (LP_L2): busy again
  input  logic [NUM_WAKE-1:0] wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] wake_preg  [NUM_WAKE],
  input  logic [NUM_SLOTS-1:0] set_valid,   // fired instruction with a destination
  input  logic [PRF_IDX_WIDTH-1:0] set_preg   [NUM_SLOTS],
  output logic [TAG_NUM-1:0]       busy_q
);

  // 3-way factored pre-decode (3x(3->8) for 9-bit preg) + parallel OR reduction
  localparam int W0      = PRF_IDX_WIDTH / 3;
  localparam int W1      = (PRF_IDX_WIDTH - W0) / 2;
  localparam int W2      = PRF_IDX_WIDTH - W0 - W1;
  localparam int N0      = 1 << W0;
  localparam int N1      = 1 << W1;
  localparam int N2_USED = ((TAG_NUM - 1) >> (W0 + W1)) + 1;

  logic [TAG_NUM-1:0] busy_d;
  logic [TAG_NUM-1:0] wake_clear;
  logic [TAG_NUM-1:0] dest_set;

  logic [NUM_WAKE-1:0][N0-1:0]      wk_d0;
  logic [NUM_WAKE-1:0][N1-1:0]      wk_d1;
  logic [NUM_WAKE-1:0][N2_USED-1:0] wk_d2;
  logic [NUM_SLOTS-1:0][N0-1:0]      st_d0;
  logic [NUM_SLOTS-1:0][N1-1:0]      st_d1;
  logic [NUM_SLOTS-1:0][N2_USED-1:0] st_d2;

  for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wk_dec
    for (genvar j = 0; j < N0; j++) begin : g_d0
      assign wk_d0[w][j] = wake_valid[w] & (wake_preg[w][W0-1:0] == W0'(j));
    end
    for (genvar j = 0; j < N1; j++) begin : g_d1
      assign wk_d1[w][j] = (wake_preg[w][W0 +: W1] == W1'(j));
    end
    for (genvar j = 0; j < N2_USED; j++) begin : g_d2
      assign wk_d2[w][j] = (wake_preg[w][W0+W1 +: W2] == W2'(j));
    end
  end

  for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st_dec
    for (genvar j = 0; j < N0; j++) begin : g_d0
      assign st_d0[i][j] = set_valid[i] & (set_preg[i][W0-1:0] == W0'(j));
    end
    for (genvar j = 0; j < N1; j++) begin : g_d1
      assign st_d1[i][j] = (set_preg[i][W0 +: W1] == W1'(j));
    end
    for (genvar j = 0; j < N2_USED; j++) begin : g_d2
      assign st_d2[i][j] = (set_preg[i][W0+W1 +: W2] == W2'(j));
    end
  end

  // Ref: Dispatch::comb_fire (busy_table_1: clear on wakeup, then set on fire)
  for (genvar p = 0; p < TAG_NUM; p++) begin : g_tag
    localparam logic [PRF_IDX_WIDTH-1:0] P_IDX = PRF_IDX_WIDTH'(p);
    localparam int P0 = int'(P_IDX[W0-1:0]);
    localparam int P1 = int'(P_IDX[W0 +: W1]);
    localparam int P2 = int'(P_IDX[W0+W1 +: W2]);

    logic [NUM_WAKE-1:0]  wk_hit;
    logic [NUM_SLOTS-1:0] st_hit;
    for (genvar w = 0; w < NUM_WAKE; w++) begin : g_wk
      assign wk_hit[w] = wk_d0[w][P0] & wk_d1[w][P1] & wk_d2[w][P2];
    end
    for (genvar i = 0; i < NUM_SLOTS; i++) begin : g_st
      assign st_hit[i] = st_d0[i][P0] & st_d1[i][P1] & st_d2[i][P2];
    end
    assign wake_clear[p] = |wk_hit;
    assign dest_set[p]   = |st_hit;
  end

  assign busy_d = dest_set | ((busy_q | cancel_v) & ~wake_clear);

  // Ref: Dispatch::seq
  always_ff @(posedge clk) begin
    if (!rst_n) busy_q <= '0;
    else        busy_q <= busy_d;
  end

endmodule

`default_nettype wire
