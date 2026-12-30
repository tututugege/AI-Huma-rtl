// Ref: back-end/Isu.cpp  Isu::comb_awake (unified broadcast), include/IssueQueue.h  IssueQueue::comb_wakeup
`default_nettype none

// Wake-up channels folded into one bit per physical register in [BASE, BASE + TAGS).
// Used for the early slow wake-up sources (DIV + LSU L3), split by register domain
// (Int: 0..PRF_NUM-1, FP: FP_TAG_BASE..).
module isu_wake_bus
  import ttg_cfg_pkg::*;
  import isu_pkg::*;
#(
  parameter int N    = WAKE_NUM,
  parameter int BASE = 0,
  parameter int TAGS = TAG_NUM
) (
  input  logic [N-1:0]             wake_valid,
  input  logic [PRF_IDX_WIDTH-1:0] wake_preg [N],
  output logic [TAGS-1:0]          woken
);

  // 3-way factored pre-decode (3x(3->8) for 9-bit preg) with shared high d12 = d1 & d2
  localparam int W0      = PRF_IDX_WIDTH / 3;
  localparam int W1      = (PRF_IDX_WIDTH - W0) / 2;
  localparam int W2      = PRF_IDX_WIDTH - W0 - W1;
  localparam int N0      = 1 << W0;
  localparam int N1      = 1 << W1;
  localparam int HI_MIN  = BASE >> (W0 + W1);
  localparam int HI_MAX  = (BASE + TAGS - 1) >> (W0 + W1);
  localparam int N2_USED = HI_MAX - HI_MIN + 1;
  localparam int N12     = N1 * N2_USED;

  logic [N-1:0][N0-1:0]      d0;
  logic [N-1:0][N1-1:0]      d1;
  logic [N-1:0][N2_USED-1:0] d2;
  logic [N-1:0][N12-1:0]     d12;

  for (genvar k = 0; k < N; k++) begin : g_dec
    for (genvar j = 0; j < N0; j++) begin : g_d0
      assign d0[k][j] = wake_valid[k] & (wake_preg[k][W0-1:0] == W0'(j));
    end
    for (genvar j = 0; j < N1; j++) begin : g_d1
      assign d1[k][j] = (wake_preg[k][W0 +: W1] == W1'(j));
    end
    for (genvar h = 0; h < N2_USED; h++) begin : g_d2
      assign d2[k][h] = (wake_preg[k][W0+W1 +: W2] == W2'(HI_MIN + h));
    end
    for (genvar h = 0; h < N2_USED; h++) begin : g_d12_h
      for (genvar j = 0; j < N1; j++) begin : g_d12_j
        assign d12[k][h * N1 + j] = d1[k][j] & d2[k][h];
      end
    end
  end

  // Ref: IssueQueue::comb_wakeup
  for (genvar r = 0; r < TAGS; r++) begin : g_tag
    localparam logic [PRF_IDX_WIDTH-1:0] TAG_IDX = PRF_IDX_WIDTH'(BASE + r);
    localparam int P0  = int'(TAG_IDX[W0-1:0]);
    localparam int P1  = int'(TAG_IDX[W0 +: W1]);
    localparam int P2  = int'(TAG_IDX[W0+W1 +: W2]) - HI_MIN;
    localparam int P12 = P2 * N1 + P1;

    logic [N-1:0] hit;
    for (genvar k = 0; k < N; k++) begin : g_hit
      assign hit[k] = d0[k][P0] & d12[k][P12];
    end
    assign woken[r] = |hit;
  end

endmodule

`default_nettype wire
