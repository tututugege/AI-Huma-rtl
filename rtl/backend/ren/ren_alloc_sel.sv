// Ref: back-end/Ren.cpp  class Ren  Ren::comb_alloc
`default_nettype none

// Hands out the first free physical registers, in order, to the slots that request one:
// request #k (k-th requester) gets free-list window entry k, valid only if k < free_count (free_ge[k+1]).
// Also exports monotonic prefix_ok[i] = (popcount(req[i:0]) <= free_count) and cumulative need_after[i]
// so ren_handshake avoids first_set/subtractor and ren_core/ren_fp avoid duplicate prefix popcounts.
module ren_alloc_sel
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int N  = DECODE_WIDTH,
  parameter int SW = $clog2(N + 1)
) (
  input  logic  [N-1:0]  req,            // slot is valid and needs a destination preg
  input  preg_t          window [N],     // free_list[head + k] (pre-registered)
  input  logic  [N:0]    free_ge,        // free_ge[k] = (free_count >= k), bit 0 is const 1'b1 (pre-registered)
  output logic  [N-1:0]  alloc_valid,    // slot got a preg
  output logic  [N-1:0]  prefix_ok,      // monotonic: slots 0..i all fit in this domain's free list
  output logic  [SW-1:0] need_after [N], // popcount(req[i:0]) for shift_amt & checkpoint head_after
  output preg_t          alloc_reg [N]   // 0 when not allocated
);

  // Direct prefix popcount per lane (0..7 bits -> 3-bit rank), faster and smaller than ttg_pick_k(8, 8).
  localparam int RW = $clog2(N);

  for (genvar i = 0; i < N; i++) begin : g_slot
    logic [RW-1:0] rank_i;
    logic [N-1:0]  pick_i;
    logic          ok_cur, ok_nxt;
    if (i == 0) begin : g_r0
      assign rank_i = '0;
    end else begin : g_rn
      logic [$clog2(i + 1)-1:0] cnt_i;
      ttg_popcount #(.N(i)) u_pc (.bits(req[i-1:0]), .count(cnt_i));
      assign rank_i = RW'(cnt_i);
    end
    for (genvar k = 0; k < N; k++) begin : g_pk
      assign pick_i[k] = req[i] & (rank_i == RW'(k)) & free_ge[k + 1];
    end
    // free_ge[rank_i] (when req[i]==0) vs free_ge[rank_i+1] (when req[i]==1)
    assign ok_cur         = free_ge[{1'b0, rank_i}];
    assign ok_nxt         = free_ge[{1'b0, rank_i} + SW'(1)];
    assign alloc_valid[i] = req[i] & ok_nxt;
    assign prefix_ok[i]   = req[i] ? ok_nxt : ok_cur;
    assign need_after[i]  = SW'(rank_i) + SW'(req[i]);
    ttg_onehot_mux #(.N(N), .W(PRF_IDX_WIDTH)) u_reg (.sel(pick_i), .data(window), .out(alloc_reg[i]));
  end

endmodule

`default_nettype wire
