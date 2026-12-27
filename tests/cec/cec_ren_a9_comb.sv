// Formal Combinational Equivalence Miter (Yosys + slang + Bitwuzla/Z3/ABC):
// Proves Wave 9 A9 ren_arch_cnt (2D per-entry direct-delta + 29b trimmed slot read muxes)
// is 100% bit-exact equivalent to the frozen 8add1a7 ren_arch_cnt reference on ALL outputs
// free[0..7] AND ALL next-state counters cnt_d[1..255] (with cnt_q[0]==1 invariant).
`default_nettype none

module cec_ren_a9_comb
  import ttg_cfg_pkg::*;
  import ren_pkg::*;
(
  input  logic [COMMIT_WIDTH-1:0]  reclaim,
  input  preg_t                    dest_preg [COMMIT_WIDTH],
  input  preg_t                    old_preg  [COMMIT_WIDTH],
  input  cnt_t                     cnt_p,
  input  logic [7:0]               p_chk,
  input  cnt_t                     cnt_old   [COMMIT_WIDTH],
  output logic                     trigger
);
  localparam int C    = COMMIT_WIDTH;
  localparam int CW   = $clog2(C + 1);
  localparam int AW   = CNT_W + CW + 1;
  localparam int IW   = $clog2(PRF_NUM);
  localparam int NP   = 2 * C;
  localparam int LO_W = IW / 2;
  localparam int HI_W = IW - LO_W;
  localparam int LO_N = 1 << LO_W;
  localparam int HI_N = (PRF_NUM + LO_N - 1) / LO_N;

  (* keep *) logic assume_ok;

  // Universally-quantified symbolic proof over ALL p_chk in [1..255] and ALL 8 commit slots:
  //   - For any p_chk in [1..255], cnt_d[p_chk] depends ONLY on cnt_q[p_chk] (= cnt_p) and inputs.
  //   - For each slot k in [0..7], free[k] depends ONLY on cnt_q[old_preg[k]] (= cnt_old[k]) and inputs,
  //     with consistency assumption: if old_preg[j] == old_preg[k], then cnt_old[j] == cnt_old[k],
  //     and if old_preg[k] == 0, cnt_old[k] == 1, and if old_preg[k] == p_chk, cnt_old[k] == cnt_p.
  logic legal_in;
  always_comb begin
    legal_in = (p_chk != 8'd0);
    for (int k = 0; k < C; k++) begin
      if (reclaim[k] && (old_preg[k] >= preg_t'(PRF_NUM))) legal_in = 1'b0;
      if ((old_preg[k] == '0) && (cnt_old[k] != cnt_t'(1))) legal_in = 1'b0;
      if ((old_preg[k] == preg_t'(p_chk)) && (cnt_old[k] != cnt_p)) legal_in = 1'b0;
      for (int j = k + 1; j < C; j++) begin
        if ((old_preg[j] == old_preg[k]) && (cnt_old[j] != cnt_old[k])) legal_in = 1'b0;
      end
    end
  end

  // =========================================================================
  // Reference: exact frozen 8add1a7 ren_arch_cnt combinational equations
  // =========================================================================
  logic [NP-1:0]         r_port_en, r_port_valid;
  preg_t                 r_port_preg [NP];
  logic [NP-1:0][NP-1:0] r_eq;
  logic [C-1:0]          r_free;
  logic [NP-1:0]         r_upd_en;
  cnt_t                  r_upd_val [NP];
  logic [NP-1:0][LO_N-1:0] r_dec_lo;
  logic [NP-1:0][HI_N-1:0] r_dec_hi;
  cnt_t                  r_cnt_p_d;

  always_comb begin
    for (int k = 0; k < C; k++) begin
      r_port_en[k]       = reclaim[k];
      r_port_preg[k]     = dest_preg[k];
      r_port_en[C + k]   = reclaim[k];
      r_port_preg[C + k] = old_preg[k];
    end
    for (int i = 0; i < NP; i++) begin
      r_port_valid[i] = r_port_en[i] && (r_port_preg[i] != '0) && (r_port_preg[i] < preg_t'(PRF_NUM));
      r_eq[i][i]      = 1'b1;
      for (int j = i + 1; j < NP; j++) begin
        r_eq[i][j] = (r_port_preg[i] == r_port_preg[j]);
        r_eq[j][i] = r_eq[i][j];
      end
    end
  end

  for (genvar k = 0; k < C; k++) begin : g_rslot
    logic [C-1:0]  inc_hit, dec_hit;
    logic [CW-1:0] n_inc, n_dec, net_dec;
    for (genvar j = 0; j < C; j++) begin : g_rolder
      assign inc_hit[j] = (j <= k) ? (reclaim[j] & r_eq[j][C + k]) : 1'b0;
      assign dec_hit[j] = (j <= k) ? (reclaim[j] & r_eq[C + j][C + k]) : 1'b0;
    end
    ttg_popcount #(.N(C)) u_rinc (.bits(inc_hit), .count(n_inc));
    ttg_popcount #(.N(C)) u_rdec (.bits(dec_hit), .count(n_dec));
    assign net_dec   = n_dec - n_inc;
    assign r_free[k] = reclaim[k] & (old_preg[k] != '0) & (n_dec >= n_inc) &
                       (cnt_old[k] == cnt_t'(net_dec));
  end

  for (genvar i = 0; i < NP; i++) begin : g_rport
    logic [C-1:0]  inc_p, dec_p;
    logic [CW-1:0] n_inc, n_dec;
    logic          dup_older;
    for (genvar k = 0; k < C; k++) begin : g_rhit
      assign inc_p[k] = reclaim[k] & r_eq[k][i];
      assign dec_p[k] = reclaim[k] & r_eq[C + k][i];
    end
    ttg_popcount #(.N(C)) u_rpinc (.bits(inc_p), .count(n_inc));
    ttg_popcount #(.N(C)) u_rpdec (.bits(dec_p), .count(n_dec));
    if (i == 0) begin : g_rnodup
      assign dup_older = 1'b0;
    end else begin : g_rdup
      logic [i-1:0] os;
      for (genvar j = 0; j < i; j++) begin : g_roj
        assign os[j] = r_port_valid[j] & r_eq[j][i];
      end
      assign dup_older = |os;
    end
    assign r_upd_en[i]  = r_port_valid[i] && !dup_older && (n_inc != n_dec);
    // When hit_p[i] == 1 at p_chk, r_port_preg[i] == p_chk so cnt_q[r_port_preg[i]] == cnt_p!
    assign r_upd_val[i] = cnt_t'(AW'(cnt_p) + AW'(n_inc) - AW'(n_dec));
    for (genvar d = 0; d < LO_N; d++) begin : g_rdlo
      assign r_dec_lo[i][d] = r_upd_en[i] & (r_port_preg[i][LO_W-1:0] == LO_W'(d));
    end
    for (genvar d = 0; d < HI_N; d++) begin : g_rdhi
      assign r_dec_hi[i][d] = (r_port_preg[i][LO_W +: HI_W] == HI_W'(d));
    end
  end

  logic [NP-1:0] r_hit_p;
  cnt_t          r_val_p;
  always_comb begin
    for (int i = 0; i < NP; i++) begin
      r_hit_p[i] = r_dec_lo[i][p_chk[LO_W-1:0]] & r_dec_hi[i][p_chk[LO_W +: HI_W]];
    end
  end
  ttg_onehot_mux #(.N(NP), .W(CNT_W)) u_rwval (.sel(r_hit_p), .data(r_upd_val), .out(r_val_p));
  assign r_cnt_p_d = (|r_hit_p) ? r_val_p : cnt_p;

  // =========================================================================
  // DUT: exact Wave 9 A9 ren_arch_cnt combinational equations
  // =========================================================================
  logic [C-1:0] d_free;

  for (genvar k = 0; k < C; k++) begin : g_dslot
    logic [C-1:0]  inc_hit, dec_hit;
    logic [CW-1:0] n_inc, n_dec;
    logic          cnt_eq_net;
    for (genvar j = 0; j < C; j++) begin : g_dolder
      if (j <= k) begin : g_dyes
        assign inc_hit[j] = reclaim[j] & (dest_preg[j] == old_preg[k]);
        assign dec_hit[j] = (j == k) ? reclaim[k] : (reclaim[j] & (old_preg[j] == old_preg[k]));
      end else begin : g_dno
        assign inc_hit[j] = 1'b0;
        assign dec_hit[j] = 1'b0;
      end
    end
    ttg_popcount #(.N(C)) u_dinc (.bits(inc_hit), .count(n_inc));
    ttg_popcount #(.N(C)) u_ddec (.bits(dec_hit), .count(n_dec));
    if (k == 0) begin : g_drd2
      logic [1:0] v;
      assign v          = {cnt_old[k][CNT_W-1:1] == '0, cnt_old[k][0]};
      assign cnt_eq_net = v[1] & (v[0] == (n_dec[0] ^ n_inc[0]));
    end else if (k <= 2) begin : g_drd3
      logic [2:0] v;
      assign v          = {cnt_old[k][CNT_W-1:2] == '0, cnt_old[k][1:0]};
      assign cnt_eq_net = v[2] & (v[1:0] == (n_dec[1:0] - n_inc[1:0]));
    end else if (k <= 6) begin : g_drd4
      logic [3:0] v;
      assign v          = {cnt_old[k][CNT_W-1:3] == '0, cnt_old[k][2:0]};
      assign cnt_eq_net = v[3] & (v[2:0] == (n_dec[2:0] - n_inc[2:0]));
    end else begin : g_drd5
      assign cnt_eq_net = (cnt_old[k] == cnt_t'(n_dec - n_inc));
    end
    assign d_free[k] = reclaim[k] & (old_preg[k] != '0) & (n_dec >= n_inc) & cnt_eq_net;
  end

  logic [C-1:0]           d_valid, o_valid;
  logic [C-1:0][LO_N-1:0] d_lo, o_lo;
  logic [C-1:0][HI_N-1:0] d_hi, o_hi;
  cnt_t                   d_cnt_p_d;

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

  always_comb begin
    logic [C-1:0]  inc_p, dec_p;
    logic [CW-1:0] n_inc_p, n_dec_p;
    for (int k = 0; k < C; k++) begin
      inc_p[k] = d_lo[k][p_chk[LO_W-1:0]] & d_hi[k][p_chk[LO_W +: HI_W]];
      dec_p[k] = o_lo[k][p_chk[LO_W-1:0]] & o_hi[k][p_chk[LO_W +: HI_W]];
    end
    n_inc_p   = popcnt_c(inc_p);
    n_dec_p   = popcnt_c(dec_p);
    d_cnt_p_d = (n_inc_p != n_dec_p) ? cnt_t'(AW'(cnt_p) + AW'(n_inc_p) - AW'(n_dec_p)) : cnt_p;
  end

  assign assume_ok = legal_in;
  assign trigger   = assume_ok && ((d_free != r_free) || (d_cnt_p_d != r_cnt_p_d));
endmodule

`default_nettype wire
