// Ref: back-end/Ren.cpp  class Ren  arch_cnt, Ren::comb_fire (commit part with move elimination)
`default_nettype none

// Move elimination: how many architectural RAT entries name each physical register. A commit slot adds one for its
// dest_preg and removes one from its old_dest_preg; the old register goes back to the free list when its count
// reaches zero. Slots are processed in order within a cycle (an older slot's increment/decrement is visible to a
// younger slot), so "slot k frees its old register" means: the count of old_preg[k] after slots 0..k is zero.
// (An old register is never re-referenced after it reaches zero within the same cycle: a younger move would have had
// to read it from the speculative RAT after the older overwrite, and it reads the overwriter's register instead.)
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
  localparam int NP   = 2 * C;
  localparam int LO_W = IW / 2;
  localparam int HI_W = IW - LO_W;
  localparam int LO_N = 1 << LO_W;
  localparam int HI_N = (PRF_NUM + LO_N - 1) / LO_N;
  localparam cnt_t [PRF_NUM-1:0] CNT_RST = {{(PRF_NUM - RAT_NUM){cnt_t'(0)}}, {RAT_NUM{cnt_t'(1)}}};

  cnt_t [PRF_NUM-1:0] cnt_q;

  // ---- shared NP x NP pairwise preg equality matrix (120 9-bit compares for C=8) ----
  logic [NP-1:0]         port_en, port_valid;
  preg_t                 port_preg [NP];
  logic [NP-1:0][NP-1:0] eq;

  always_comb begin
    for (int k = 0; k < C; k++) begin
      port_en[k]       = reclaim[k];
      port_preg[k]     = dest_preg[k];
      port_en[C + k]   = reclaim[k];
      port_preg[C + k] = old_preg[k];
    end
    for (int i = 0; i < NP; i++) begin
      // p == 0 is permanently owned by x0 and never reclaimed; skip tracking it so cnt_q[p!=0] <= 31 fits in 5b
      port_valid[i] = port_en[i] && (port_preg[i] != '0) && (port_preg[i] < preg_t'(PRF_NUM));
      eq[i][i]      = 1'b1;
      for (int j = i + 1; j < NP; j++) begin
        eq[i][j] = (port_preg[i] == port_preg[j]);
        eq[j][i] = eq[i][j];
      end
    end
  end

  // ---- which slots free their old register ----
  for (genvar k = 0; k < C; k++) begin : g_slot
    logic [C-1:0]  inc_hit, dec_hit;
    logic [CW-1:0] n_inc, n_dec, net_dec;
    for (genvar j = 0; j < C; j++) begin : g_older
      if (j <= k) begin : g_yes
        assign inc_hit[j] = reclaim[j] & eq[j][C + k];
        assign dec_hit[j] = reclaim[j] & eq[C + j][C + k];
      end else begin : g_no
        assign inc_hit[j] = 1'b0;
        assign dec_hit[j] = 1'b0;
      end
    end
    ttg_popcount #(.N(C)) u_inc (.bits(inc_hit), .count(n_inc));
    ttg_popcount #(.N(C)) u_dec (.bits(dec_hit), .count(n_dec));
    // cnt_q[p] + n_inc - n_dec == 0  <=>  (n_dec >= n_inc) & (cnt_q[p] == n_dec - n_inc)
    assign net_dec = n_dec - n_inc;
    assign free[k] = reclaim[k] & (old_preg[k] != '0) & (n_dec >= n_inc) &
                     (cnt_q[old_preg[k][IW-1:0]] == cnt_t'(net_dec));
`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      (reclaim[k] && (old_preg[k] != '0)) |-> ((AW'(cnt_q[old_preg[k][IW-1:0]]) + AW'(n_inc)) >= AW'(n_dec)))
      else $error("[ren_arch_cnt] underflow on slot %0d old_preg=%0d cnt=%0d inc=%0d dec=%0d",
                  k, old_preg[k], cnt_q[old_preg[k][IW-1:0]], n_inc, n_dec);
    assert property (@(posedge clk) disable iff (!rst_n)
      free[k] |-> (old_preg[k] != '0))
      else $error("[ren_arch_cnt] p0 reclaimed on slot %0d", k);
`endif
  end

  // ---- sparse port-based net delta computation (<= NP distinct pregs touched per cycle) ----
  logic [NP-1:0]           upd_en;
  cnt_t                    upd_val [NP];
  logic [NP-1:0][LO_N-1:0] dec_lo;
  logic [NP-1:0][HI_N-1:0] dec_hi;

  for (genvar i = 0; i < NP; i++) begin : g_port
    logic [C-1:0]  inc_p, dec_p;
    logic [CW-1:0] n_inc, n_dec;
    logic          dup_older;
    for (genvar k = 0; k < C; k++) begin : g_hit
      assign inc_p[k] = reclaim[k] & eq[k][i];
      assign dec_p[k] = reclaim[k] & eq[C + k][i];
    end
    ttg_popcount #(.N(C)) u_inc (.bits(inc_p), .count(n_inc));
    ttg_popcount #(.N(C)) u_dec (.bits(dec_p), .count(n_dec));
    if (i == 0) begin : g_nodup
      assign dup_older = 1'b0;
    end else begin : g_dup
      logic [i-1:0] older_same;
      for (genvar j = 0; j < i; j++) begin : g_oj
        assign older_same[j] = port_valid[j] & eq[j][i];
      end
      assign dup_older = |older_same;
    end
    assign upd_en[i]  = port_valid[i] && !dup_older && (n_inc != n_dec);
    assign upd_val[i] = cnt_t'(AW'(cnt_q[port_preg[i][IW-1:0]]) + AW'(n_inc) - AW'(n_dec));
`ifndef SYNTHESIS
    assert property (@(posedge clk) disable iff (!rst_n)
      upd_en[i] |-> ((AW'(cnt_q[port_preg[i][IW-1:0]]) + AW'(n_inc) - AW'(n_dec)) < AW'(RAT_NUM)))
      else $error("[ren_arch_cnt] overflow on port %0d preg=%0d cnt=%0d inc=%0d dec=%0d",
                  i, port_preg[i], cnt_q[port_preg[i][IW-1:0]], n_inc, n_dec);
`endif
    for (genvar d = 0; d < LO_N; d++) begin : g_dlo
      assign dec_lo[i][d] = upd_en[i] & (port_preg[i][LO_W-1:0] == LO_W'(d));
    end
    for (genvar d = 0; d < HI_N; d++) begin : g_dhi
      assign dec_hi[i][d] = (port_preg[i][LO_W +: HI_W] == HI_W'(d));
    end
  end

  logic [PRF_NUM-1:0] we;
  cnt_t [PRF_NUM-1:0] wval;
  for (genvar p = 0; p < PRF_NUM; p++) begin : g_wr
    localparam logic [IW-1:0] P_IDX = IW'(p);
    localparam int P_LO = int'(P_IDX[LO_W-1:0]);
    localparam int P_HI = int'(P_IDX[LO_W +: HI_W]);
    logic [NP-1:0] hit_p;
    cnt_t          val_p;
    for (genvar i = 0; i < NP; i++) begin : g_h
      assign hit_p[i] = dec_lo[i][P_LO] & dec_hi[i][P_HI];
    end
    ttg_onehot_mux #(.N(NP), .W(CNT_W)) u_wval (.sel(hit_p), .data(upd_val), .out(val_p));
    assign we[p]   = |hit_p;
    assign wval[p] = val_p;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      cnt_q <= CNT_RST;
    end else begin
      for (int p = 0; p < PRF_NUM; p++) begin
        if (we[p]) cnt_q[p] <= wval[p];
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) cnt_q[0] >= cnt_t'(1))
    else $error("[ren_arch_cnt] cnt_q[0]=%0d < 1", cnt_q[0]);
`endif

endmodule

`default_nettype wire
