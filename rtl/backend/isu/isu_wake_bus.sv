// Ref: back-end/Isu.cpp  Isu::comb_awake (unified broadcast), include/IssueQueue.h  IssueQueue::comb_wakeup
`default_nettype none

// Wake-up channels folded into one bit per physical register in [BASE, BASE + TAGS).
// Used for the registered slow wake-up sources, split by register domain (Int: 0..PRF_NUM-1, FP: FP_TAG_BASE..).
// Wave 8 W8-D: pre-factors d12 = d1 & d2 per channel (2-input AND per tag) and replaces flat |hit with an
// arrival-grouped balanced 4-ary OR tree placing late prf_awake [0..3], LSU L3 [N-6..N-3], and LSU WBP [N-2..N-1]
// directly at the 2-level root (cuts 6-level RVT daisy chain on #05/#13).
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

    // Arrival-grouped balanced 4-ary OR tree for isu slow buses (u_wake_int N=20, u_wake_fp N=45):
    //   [0..3]     : prf_awake load WB (mid-late) -> 1-level 4-ary leaf into root
    //   [4..N-7]   : registered MUL/DIV/FP_RAW (early) -> balanced 4-ary subtree
    //   [N-6..N-3] : LSU L3 (mid-late) -> 1-level 4-ary leaf into root
    //   [N-2..N-1] : LSU WBP (late) -> 1-level 2-ary leaf into root
    if (N >= 10) begin : g_or_tree
      localparam int EARLY_N = N - 10;
      localparam int L1_N    = (EARLY_N > 0) ? ((EARLY_N + 3) / 4) : 1;
      localparam int L2_N    = (L1_N + 3) / 4;

      logic ld_or, l3_or, wbp_or, early_or;
      assign ld_or  = (hit[0]   | hit[1])   | (hit[2]   | hit[3]);
      assign l3_or  = (hit[N-6] | hit[N-5]) | (hit[N-4] | hit[N-3]);
      assign wbp_or =  hit[N-2] | hit[N-1];

      if (EARLY_N == 0) begin : g_no_early
        assign early_or = 1'b0;
      end else begin : g_early
        logic [L1_N-1:0] l1;
        logic [L2_N-1:0] l2;
        for (genvar g = 0; g < L1_N; g++) begin : g_l1
          localparam int LO = 4 + g * 4;
          localparam int REM = (4 + EARLY_N) - LO;
          if (REM >= 4) begin : g4
            assign l1[g] = (hit[LO] | hit[LO+1]) | (hit[LO+2] | hit[LO+3]);
          end else if (REM == 3) begin : g3
            assign l1[g] = (hit[LO] | hit[LO+1]) | hit[LO+2];
          end else if (REM == 2) begin : g2
            assign l1[g] = hit[LO] | hit[LO+1];
          end else begin : g1
            assign l1[g] = hit[LO];
          end
        end
        for (genvar g = 0; g < L2_N; g++) begin : g_l2
          localparam int LO = g * 4;
          localparam int REM = L1_N - LO;
          if (REM >= 4) begin : g4
            assign l2[g] = (l1[LO] | l1[LO+1]) | (l1[LO+2] | l1[LO+3]);
          end else if (REM == 3) begin : g3
            assign l2[g] = (l1[LO] | l1[LO+1]) | l1[LO+2];
          end else if (REM == 2) begin : g2
            assign l2[g] = l1[LO] | l1[LO+1];
          end else begin : g1
            assign l2[g] = l1[LO];
          end
        end
        if (L2_N == 1) begin : g_l3_1
          assign early_or = l2[0];
        end else if (L2_N == 2) begin : g_l3_2
          assign early_or = l2[0] | l2[1];
        end else if (L2_N == 3) begin : g_l3_3
          assign early_or = (l2[0] | l2[1]) | l2[2];
        end else begin : g_l3_n
          assign early_or = |l2;
        end
      end

      // Root: combine early + l3 + ld + wbp (late wbp/ld sit directly at root)
      assign woken[r] = (early_or | l3_or) | (ld_or | wbp_or);
    end else begin : g_or_flat
      assign woken[r] = |hit;
    end
  end

endmodule

`default_nettype wire
