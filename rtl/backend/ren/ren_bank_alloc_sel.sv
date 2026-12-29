// Ref: back-end/Ren.cpp  Ren::comb_rename (v4a_2p2_lsu2: INT_WB_REN_BAL=2, INT_WB_IQ_MODE=1)
`default_nettype none

// 4-bank INT register allocator with split ALU/LD round-robin + clockwise fallback:
//   - CSR / DIV are restricted to banks 0..1 (amask = 4'b0011 -> IQ_INT0); all other INT ops may use 0..3.
//   - LOAD / AMO advance rr_ld; all other INT ops advance rr_alu.
//   - Enforces S6a conservative Hi-pool budget (hi_ge[1..N]) and stalls in-order on first unsatisfied lane.
module ren_bank_alloc_sel
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N     = DECODE_WIDTH,
  parameter int NBANK = PRF_BANK_NUM,
  parameter int SW    = $clog2(N + 1),
  parameter int NP_B  = PRF_NUM / NBANK,
  parameter int PW    = $clog2(NP_B) + 1
) (
  input  logic [N-1:0]  req,
  input  logic [N-1:0]  is_csr_div,
  input  logic [N-1:0]  is_ld,
  input  preg_t         window       [NBANK][N],
  input  logic [PW-1:0] b_free_count [NBANK],
  input  logic [N:1]    hi_ge,
  input  logic [1:0]    rr_alu_in,
  input  logic [1:0]    rr_ld_in,
  output logic [N-1:0]  alloc_valid,
  output logic [N-1:0]  prefix_ok,
  output preg_t         alloc_reg    [N],
  output logic [SW-1:0] b_need_after [N][NBANK],
  output logic [1:0]    rr_alu_after [N],
  output logic [1:0]    rr_ld_after  [N]
);

  localparam int BW = $clog2(N);

  always_comb begin
    logic [SW-1:0]    b_rem  [NBANK];
    logic [SW-1:0]    b_used [NBANK];
    logic [SW-1:0]    tot_used;
    logic [1:0]       r_alu, r_ld;
    logic             stalled;
    logic [NBANK-1:0] amask;
    logic [1:0]       start_b, pick_b, cand;
    logic             found_b, hi_ok;

    for (int b = 0; b < NBANK; b++) begin
      b_rem[b]  = (b_free_count[b] >= PW'(N)) ? SW'(N) : SW'(b_free_count[b][SW-1:0]);
      b_used[b] = '0;
    end
    tot_used = '0;
    r_alu    = rr_alu_in;
    r_ld     = rr_ld_in;
    stalled  = 1'b0;
    amask    = '0;
    start_b  = '0;
    pick_b   = '0;
    cand     = '0;
    found_b  = 1'b0;
    hi_ok    = 1'b0;

    for (int i = 0; i < N; i++) begin
      alloc_valid[i] = 1'b0;
      alloc_reg[i]   = '0;
      if (req[i]) begin
        amask   = is_csr_div[i] ? 4'b0011 : 4'b1111;
        start_b = is_ld[i] ? r_ld : r_alu;
        found_b = 1'b0;
        pick_b  = 2'd0;
        for (int k = 0; k < NBANK; k++) begin
          cand = start_b + 2'(k);
          if (!found_b && amask[cand] && (b_rem[cand] != '0)) begin
            found_b = 1'b1;
            pick_b  = cand;
          end
        end
        hi_ok = (tot_used < SW'(N)) ? hi_ge[tot_used + SW'(1)] : 1'b0;
        if (!stalled && found_b && hi_ok) begin
          alloc_valid[i] = 1'b1;
          alloc_reg[i]   = window[pick_b][b_used[pick_b][BW-1:0]];
          b_rem[pick_b]  = b_rem[pick_b] - SW'(1);
          b_used[pick_b] = b_used[pick_b] + SW'(1);
          tot_used       = tot_used + SW'(1);
          if (is_ld[i]) r_ld  = pick_b + 2'd1;
          else          r_alu = pick_b + 2'd1;
        end else begin
          stalled = 1'b1;
        end
      end
      prefix_ok[i]    = !stalled;
      rr_alu_after[i] = r_alu;
      rr_ld_after[i]  = r_ld;
      for (int b = 0; b < NBANK; b++) begin
        b_need_after[i][b] = b_used[b];
      end
    end
  end

endmodule

`default_nettype wire
