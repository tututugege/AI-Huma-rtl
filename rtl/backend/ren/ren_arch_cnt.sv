// Ref: back-end/Ren.cpp  class Ren  arch_cnt, Ren::comb_fire (commit part with move elimination)
`default_nettype none

// Move elimination: how many architectural RAT entries name each physical register. A commit slot adds one for its
// dest_preg and removes one from its old_dest_preg; the old register goes back to the free list when its count
// reaches zero. Slots are processed in order within a cycle (an older slot's increment/decrement is visible to a
// younger slot), so "slot k frees its old register" means: the count of old_preg[k] after slots 0..k is zero.
//
// Wave 9 A9 (0-cycle bit-exact area slimming):
//   - Write path: 2D pre-decode of dest_preg[0..C-1] & old_preg[0..C-1] feeds per-entry p=1..PRF_NUM-1 direct
//     local delta (cnt_q[p] + popcount(inc_p) - popcount(dec_p)), eliminating all 16x 256:1 g_port read muxes,
//     all 256x 16:1x5b u_wval write crossbars, and 56 redundant pairwise compares (p=0 is tied constant 1).
//   - Read path (free[0..C-1]): width-trimmed 256:1 read muxes exploiting net_dec <= k + 1 (29b total vs 120b).
module ren_arch_cnt
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
#(
  parameter int C  = COMMIT_WIDTH,
  parameter int CW = $clog2(C + 1)
) (
  input  logic          clk,
  input  logic          rst_n,
  input  logic [C-1:0]  reclaim,          // slot retires a destination (no exception, no interrupt)
  input  preg_t         dest_preg [C],
  input  preg_t         old_preg [C],
  output logic [C-1:0]  free              // slot returns its old register to the free list
);

  localparam int AW   = CNT_W + CW + 1;
  localparam int IW   = $clog2(PRF_NUM);   // integer registers only: FP registers (tags >= FP_TAG_BASE) never get here
  localparam int LO_W = IW / 2;
  localparam int HI_W = IW - LO_W;
  localparam int LO_N = 1 << LO_W;
  localparam int HI_N = (PRF_NUM + LO_N - 1) / LO_N;
  localparam cnt_t [PRF_NUM-1:1] CNT_RST = {{(PRF_NUM - RAT_NUM){cnt_t'(0)}}, {(RAT_NUM - 1){cnt_t'(1)}}};

  cnt_t [PRF_NUM-1:1] cnt_mem_q;
  cnt_t [PRF_NUM-1:0] cnt_view;

  // p == 0 is permanently owned by x0 and never reclaimed; tie cnt_view[0] to constant 1 (saves 5 FFs + update logic).
  assign cnt_view[0]           = cnt_t'(1);
  assign cnt_view[PRF_NUM-1:1] = cnt_mem_q;

  // ---- slot-side width-trimmed 256:1 read views & triangular equality compares (64 compares vs 120) ----
  // For slot k (0..C-1), n_dec <= k + 1, so net_dec = n_dec - n_inc <= k + 1.
  //   k == 0    : net_dec in [0..1] -> need {cnt[4:1]==0, cnt[0]}   (2 bits)
  //   k in 1..2 : net_dec in [0..3] -> need {cnt[4:2]==0, cnt[1:0]} (3 bits)
  //   k in 3..6 : net_dec in [0..7] -> need {cnt[4:3]==0, cnt[2:0]} (4 bits)
  //   k >= 7    : net_dec in [0..8] -> need cnt[4:0]                (5 bits)
  logic [1:0] rd_v2 [PRF_NUM];
  logic [2:0] rd_v3 [PRF_NUM];
  logic [3:0] rd_v4 [PRF_NUM];

  always_comb begin
    for (int p = 0; p < PRF_NUM; p++) begin
      rd_v2[p] = {cnt_view[p][CNT_W-1:1] == '0, cnt_view[p][0]};
      rd_v3[p] = {cnt_view[p][CNT_W-1:2] == '0, cnt_view[p][1:0]};
      rd_v4[p] = {cnt_view[p][CNT_W-1:3] == '0, cnt_view[p][2:0]};
    end
  end

  for (genvar k = 0; k < C; k++) begin : g_slot
    logic [C-1:0]  inc_hit, dec_hit;
    logic [CW-1:0] n_inc, n_dec;
    logic          cnt_eq_net;
    logic [IW-1:0] old_idx;
    assign old_idx = old_preg[k][IW-1:0];

    for (genvar j = 0; j < C; j++) begin : g_older
      if (j <= k) begin : g_yes
        assign inc_hit[j] = reclaim[j] & (dest_preg[j] == old_preg[k]);
        assign dec_hit[j] = (j == k) ? reclaim[k] : (reclaim[j] & (old_preg[j] == old_preg[k]));
      end else begin : g_no
        assign inc_hit[j] = 1'b0;
        assign dec_hit[j] = 1'b0;
      end
    end

    ttg_popcount #(.N(C)) u_inc (.bits(inc_hit), .count(n_inc));
    ttg_popcount #(.N(C)) u_dec (.bits(dec_hit), .count(n_dec));

    if (k == 0) begin : g_rd2
      logic [1:0] v;
      logic       net0;
      assign v          = rd_v2[old_idx];
      assign net0       = n_dec[0] ^ n_inc[0];
      assign cnt_eq_net = v[1] & (v[0] == net0);
    end else if (k <= 2) begin : g_rd3
      logic [2:0] v;
      logic [1:0] net2;
      assign v          = rd_v3[old_idx];
      assign net2       = n_dec[1:0] - n_inc[1:0];
      assign cnt_eq_net = v[2] & (v[1:0] == net2);
    end else if (k <= 6) begin : g_rd4
      logic [3:0] v;
      logic [2:0] net3;
      assign v          = rd_v4[old_idx];
      assign net3       = n_dec[2:0] - n_inc[2:0];
      assign cnt_eq_net = v[3] & (v[2:0] == net3);
    end else begin : g_rd5
      logic [CW-1:0] net_dec;
      assign net_dec    = n_dec - n_inc;
      assign cnt_eq_net = (cnt_view[old_idx] == cnt_t'(net_dec));
    end

    // Note: old_preg is always an INT tag (< PRF_NUM) when reclaim[k]==1; keep identical guard to baseline.
    assign free[k] = reclaim[k] & (old_preg[k] != '0) & (n_dec >= n_inc) & cnt_eq_net;

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      (reclaim[k] && (old_preg[k] != '0)) |-> ((AW'(cnt_view[old_idx]) + AW'(n_inc)) >= AW'(n_dec)))
      else $error("[ren_arch_cnt] underflow on slot %0d old_preg=%0d cnt=%0d inc=%0d dec=%0d",
                  k, old_preg[k], cnt_view[old_idx], n_inc, n_dec);
    assert property (@(posedge clk) disable iff (!rst_n)
      free[k] |-> (old_preg[k] != '0))
      else $error("[ren_arch_cnt] p0 reclaimed on slot %0d", k);
`endif
  end

  // ---- 2D pre-decoded per-entry direct delta update (p = 1..PRF_NUM-1) ----
  logic [C-1:0]           d_valid, o_valid;
  logic [C-1:0][LO_N-1:0] d_lo, o_lo;
  logic [C-1:0][HI_N-1:0] d_hi, o_hi;

  always_comb begin
    for (int k = 0; k < C; k++) begin
      d_valid[k] = reclaim[k] && (dest_preg[k] != '0) && (dest_preg[k] < preg_t'(PRF_NUM));
      o_valid[k] = reclaim[k] && (old_preg[k]  != '0) && (old_preg[k]  < preg_t'(PRF_NUM));
      for (int d = 0; d < LO_N; d++) begin
        d_lo[k][d] = d_valid[k] && (dest_preg[k][LO_W-1:0] == LO_W'(d));
        o_lo[k][d] = o_valid[k] && (old_preg[k][LO_W-1:0]  == LO_W'(d));
      end
      for (int d = 0; d < HI_N; d++) begin
        d_hi[k][d] = (dest_preg[k][LO_W +: HI_W] == HI_W'(d));
        o_hi[k][d] = (old_preg[k][LO_W +: HI_W]  == HI_W'(d));
      end
    end
  end

  function automatic logic [CW-1:0] popcnt_c(input logic [C-1:0] bits);
    logic [CW-1:0] acc;
    acc = '0;
    for (int j = 0; j < C; j++) acc = acc + {{(CW-1){1'b0}}, bits[j]};
    return acc;
  endfunction

  logic [PRF_NUM-1:1] we;
  cnt_t [PRF_NUM-1:1] wval;

  for (genvar p = 1; p < PRF_NUM; p++) begin : g_wr
    localparam logic [IW-1:0] P_IDX = IW'(p);
    localparam int P_LO = int'(P_IDX[LO_W-1:0]);
    localparam int P_HI = int'(P_IDX[LO_W +: HI_W]);
    logic [C-1:0]  inc_p, dec_p;
    logic [CW-1:0] n_inc_p, n_dec_p;

    always_comb begin
      for (int k = 0; k < C; k++) begin
        inc_p[k] = d_lo[k][P_LO] & d_hi[k][P_HI];
        dec_p[k] = o_lo[k][P_LO] & o_hi[k][P_HI];
      end
      n_inc_p = popcnt_c(inc_p);
      n_dec_p = popcnt_c(dec_p);
      we[p]   = (n_inc_p != n_dec_p);
      wval[p] = cnt_t'(AW'(cnt_mem_q[p]) + AW'(n_inc_p) - AW'(n_dec_p));
    end

`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      we[p] |-> ((AW'(cnt_mem_q[p]) + AW'(n_inc_p) - AW'(n_dec_p)) < AW'(RAT_NUM)))
      else $error("[ren_arch_cnt] overflow on preg=%0d cnt=%0d inc=%0d dec=%0d",
                  p, cnt_mem_q[p], n_inc_p, n_dec_p);
`endif
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnt_mem_q <= CNT_RST;
    end else begin
      for (int p = 1; p < PRF_NUM; p++) begin
        if (we[p]) cnt_mem_q[p] <= wval[p];
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) cnt_view[0] >= cnt_t'(1))
    else $error("[ren_arch_cnt] cnt_view[0]=%0d < 1", cnt_view[0]);
`endif

endmodule

`default_nettype wire
