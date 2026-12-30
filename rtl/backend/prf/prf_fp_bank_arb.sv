// Ref: back-end/Exu/Exu.cpp  Exu::ready (EXP-121 flagship RR-stage 2-Bank x 4R/bank FP PRF bank arbiter)
`default_nettype none

// Pure combinational same-uop dedup + per-bank top-4 arbiter for banked FP PRF (10R -> 2B x 4R).
// Wave 12 P1-6: single production path (all qualifiers launch at t=0 from pure FFs in iss_rr_reg;
//   dead PRE_DUP=0 / g_sklansky / g_addr_gen / g_gen arms and dup_req_valid port removed).
// Fixed static priority order (lowest index = highest priority):
//   0..2 : FP0 (Port 13) src1, src2, src3  (uop_grp 0, 3 comps; r < 4 -> NEVER cancels!)
//   3..5 : FP1 (Port 14) src1, src2, src3  (uop_grp 1, 3 comps; r=3 always ok)
//   6..7 : FP2 (Port 15) src1, src2        (uop_grp 2, 1 comp; dead fsrc3 pruned!)
//   8    : STD0 (Port 11) src2             (uop_grp 3, 0 comps)
//   9    : STD1 (Port 12) src2             (uop_grp 4, 0 comps)
module prf_fp_bank_arb import ttg_cfg_pkg::*; #(
  parameter int NREQ     = 10,
  parameter int NBANK    = FPRF_RD_BANK_NUM,
  parameter int K        = FPRF_RD_BANK_PORTS,
  parameter int FP_N     = FPRF_NUM,
  parameter int FP_W     = $clog2(FP_N),
  parameter int BANK_W   = $clog2(NBANK),
  parameter int ROW_N    = FP_N / NBANK,
  parameter int ROW_W    = FP_W - BANK_W,
  parameter int ROW_LO_W = 3,
  parameter int ROW_HI_W = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N = 1 << ROW_LO_W,
  parameter int ROW_HI_N = (ROW_N + ROW_LO_N - 1) / ROW_LO_N,
  parameter int N_DUP_W  = 7
) (
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: req_valid[3:0] unused (r<K); req_preg[0] pre-decoded
  input  logic [NREQ-1:0]             req_valid,
  input  logic [NBANK-1:0][NREQ-1:0]  pre_b_req,
  input  logic [NBANK-1:0][NREQ-1:0]  pre_is_unique,
  input  logic [N_DUP_W-1:0]          pre_dup_cmp,
  input  logic [FP_W-1:0]             req_preg   [NREQ],
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NBANK*K*ROW_LO_N-1:0] bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0] bank_rd_hi,
  output logic [NBANK*K-1:0]          rd_sel     [NREQ],
  output logic [NREQ-1:0]             req_ok
);

  localparam int ROW_2D_W = ROW_HI_N + ROW_LO_N;
  localparam int NP       = NREQ - 1;

`ifndef SYNTHESIS
  if (NREQ != 10 || NBANK != 2 || K != 4 || N_DUP_W != 7) begin : g_cfg_chk
    $error("prf_fp_bank_arb: requires production 10R -> 2B x 4R config (N_DUP_W=7)");
  end
`endif

  function automatic int dup_base(int r);
    if (r < 3) return 0;
    if (r < 6) return 3;
    if (r < 8) return 6;
    return r;
  endfunction

  function automatic int dup_offset(int r);
    int off = 0;
    for (int i = 0; i < r; i++) off += (i - dup_base(i));
    return off;
  endfunction

  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];

  for (genvar r = 0; r < NREQ; r++) begin : g_pre
    logic [ROW_LO_W-1:0] r_lo;
    logic [ROW_HI_W-1:0] r_hi;
    logic [ROW_LO_N-1:0] lo_oh;
    logic [ROW_HI_N-1:0] hi_oh;
    assign r_lo = req_preg[r][BANK_W +: ROW_LO_W];
    assign r_hi = req_preg[r][BANK_W + ROW_LO_W +: ROW_HI_W];
    for (genvar j = 0; j < ROW_LO_N; j++) begin : g_lo
      assign lo_oh[j] = (r_lo == ROW_LO_W'(j));
    end
    for (genvar j = 0; j < ROW_HI_N; j++) begin : g_hi
      assign hi_oh[j] = (r_hi == ROW_HI_W'(j));
    end
    assign row_2d_oh[r] = {hi_oh, lo_oh};
  end

  logic [K-1:0]    b_sel    [NBANK * NREQ];
  logic [NREQ-1:K] b_req_hi [NBANK];
  logic [NP-1:K-1] pfull_hi [NBANK];

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    /* verilator lint_off UNUSEDSIGNAL */   // waiver: r=0,3 (NJ=0, r<K) use is_unique directly
    logic [NREQ-1:0] b_req;
    /* verilator lint_on UNUSEDSIGNAL */
    logic [NREQ-1:0] is_unique;
    logic [NP-1:0]   p1_fin, p2_fin, p3_fin, p4_fin;
    logic [NREQ-1:0] grant_oh [K];

    assign b_req       = pre_b_req[b];
    assign is_unique   = pre_is_unique[b];
    assign b_req_hi[b] = b_req[NREQ-1:K];

    // 3-block compressed zero-XOR thermometer tree (G0=0..2, G1=3..5, G2=6..8)
    logic p01_1, p01_2, p34_1, p34_2, p67_1, p67_2;
    logic g0_1, g0_2, g0_3, g1_1, g1_2, g1_3, g2_1, g2_2, g2_3;
    logic p05_1, p05_2, p05_3, p05_4;
    logic p12_1, p12_2, p12_3, p12_4;

    assign p01_1 = is_unique[0] | is_unique[1];
    assign p01_2 = is_unique[0] & is_unique[1];
    assign g0_1  = p01_1 | is_unique[2];
    assign g0_2  = p01_2 | (p01_1 & is_unique[2]);
    assign g0_3  = p01_2 & is_unique[2];

    assign p34_1 = is_unique[3] | is_unique[4];
    assign p34_2 = is_unique[3] & is_unique[4];
    assign g1_1  = p34_1 | is_unique[5];
    assign g1_2  = p34_2 | (p34_1 & is_unique[5]);
    assign g1_3  = p34_2 & is_unique[5];

    assign p67_1 = is_unique[6] | is_unique[7];
    assign p67_2 = is_unique[6] & is_unique[7];
    assign g2_1  = p67_1 | is_unique[8];
    assign g2_2  = p67_2 | (p67_1 & is_unique[8]);
    assign g2_3  = p67_2 & is_unique[8];

    assign p05_1 = g0_1 | g1_1;
    assign p05_2 = g0_2 | g1_2 | (g0_1 & g1_1);
    assign p05_3 = g0_3 | g1_3 | (g0_2 & g1_1) | (g0_1 & g1_2);
    assign p05_4 = (g0_3 & g1_1) | (g0_2 & g1_2) | (g0_1 & g1_3);

    assign p12_1 = g1_1 | g2_1;
    assign p12_2 = g1_2 | g2_2 | (g1_1 & g2_1);
    assign p12_3 = g1_3 | g2_3 | (g1_2 & g2_1) | (g1_1 & g2_2);
    assign p12_4 = (g1_3 & g2_1) | (g1_2 & g2_2) | (g1_1 & g2_3);

    assign p1_fin[0] = is_unique[0];
    assign p2_fin[0] = 1'b0;
    assign p3_fin[0] = 1'b0;
    assign p4_fin[0] = 1'b0;

    assign p1_fin[1] = p01_1;
    assign p2_fin[1] = p01_2;
    assign p3_fin[1] = 1'b0;
    assign p4_fin[1] = 1'b0;

    assign p1_fin[2] = g0_1;
    assign p2_fin[2] = g0_2;
    assign p3_fin[2] = g0_3;
    assign p4_fin[2] = 1'b0;

    assign p1_fin[3] = g0_1 | is_unique[3];
    assign p2_fin[3] = g0_2 | (g0_1 & is_unique[3]);
    assign p3_fin[3] = g0_3 | (g0_2 & is_unique[3]);
    assign p4_fin[3] = g0_3 & is_unique[3];

    assign p1_fin[4] = g0_1 | p34_1;
    assign p2_fin[4] = g0_2 | p34_2 | (g0_1 & p34_1);
    assign p3_fin[4] = g0_3 | (g0_2 & p34_1) | (g0_1 & p34_2);
    assign p4_fin[4] = (g0_3 & p34_1) | (g0_2 & p34_2);

    assign p1_fin[5] = p05_1;
    assign p2_fin[5] = p05_2;
    assign p3_fin[5] = p05_3;
    assign p4_fin[5] = p05_4;

    assign p1_fin[6] = p05_1 | is_unique[6];
    assign p2_fin[6] = p05_2 | (p05_1 & is_unique[6]);
    assign p3_fin[6] = p05_3 | (p05_2 & is_unique[6]);
    assign p4_fin[6] = p05_4 | (p05_3 & is_unique[6]);

    assign p1_fin[7] = p05_1 | p67_1;
    assign p2_fin[7] = p05_2 | p67_2 | (p05_1 & p67_1);
    assign p3_fin[7] = p05_3 | (p05_2 & p67_1) | (p05_1 & p67_2);
    assign p4_fin[7] = p05_4 | (p05_3 & p67_1) | (p05_2 & p67_2);

    assign p1_fin[8] = g0_1 | p12_1;
    assign p2_fin[8] = g0_2 | p12_2 | (g0_1 & p12_1);
    assign p3_fin[8] = g0_3 | p12_3 | (g0_2 & p12_1) | (g0_1 & p12_2);
    assign p4_fin[8] = p12_4 | (g0_3 & p12_1) | (g0_2 & p12_2) | (g0_1 & p12_3);

    assign pfull_hi[b] = p4_fin[NP-1:K-1];

    for (genvar r = 0; r < NREQ; r++) begin : g_pick4
      if (r == 0) begin : g_r0
        assign grant_oh[0][0] = is_unique[0];
        assign grant_oh[1][0] = 1'b0;
        assign grant_oh[2][0] = 1'b0;
        assign grant_oh[3][0] = 1'b0;
      end else begin : g_rn
        assign grant_oh[0][r] = is_unique[r] & ~p1_fin[r - 1];
        assign grant_oh[1][r] = is_unique[r] &  p1_fin[r - 1] & ~p2_fin[r - 1];
        assign grant_oh[2][r] = is_unique[r] &  p2_fin[r - 1] & ~p3_fin[r - 1];
        assign grant_oh[3][r] = is_unique[r] &  p3_fin[r - 1] & ~p4_fin[r - 1];
      end
    end

    // Arrival-ordered 2-level inverting root: r=0..7 fold into dont_touch early_n,
    // late r=8..9 (STD0/1) enter via AOI22 -> root NAND2 (2 lv total).
    for (genvar k = 0; k < K; k++) begin : g_addr
      (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
      logic [ROW_2D_W-1:0] p_n [4];
      logic [ROW_2D_W-1:0] p89_n, rd_2d_oh;
      for (genvar j = 0; j < 4; j++) begin : g_p
        assign p_n[j] = ~((row_2d_oh[2*j]     & {ROW_2D_W{grant_oh[k][2*j]}}) |
                          (row_2d_oh[2*j + 1] & {ROW_2D_W{grant_oh[k][2*j + 1]}}));
      end
      assign early_n  = (p_n[0] & p_n[1]) & (p_n[2] & p_n[3]);
      assign p89_n    = ~((row_2d_oh[8] & {ROW_2D_W{grant_oh[k][8]}}) |
                          (row_2d_oh[9] & {ROW_2D_W{grant_oh[k][9]}}));
      assign rd_2d_oh = ~(early_n & p89_n);

      assign bank_rd_lo[(b * K + k) * ROW_LO_N +: ROW_LO_N] = rd_2d_oh[ROW_LO_N-1:0];
      assign bank_rd_hi[(b * K + k) * ROW_HI_N +: ROW_HI_N] = rd_2d_oh[ROW_LO_N +: ROW_HI_N];
    end

    for (genvar r = 0; r < NREQ; r++) begin : g_sel
      localparam int J0  = dup_base(r);
      localparam int NJ  = r - J0;
      localparam int OFF = dup_offset(r);
      for (genvar k = 0; k < K; k++) begin : g_k
        if (NJ > 0) begin : g_dup_sel
          logic [NJ-1:0] dup_grant_v;
          for (genvar m = 0; m < NJ; m++) begin : g_dg
            assign dup_grant_v[m] = pre_dup_cmp[OFF + m] & grant_oh[k][J0 + m];
          end
          assign b_sel[b * NREQ + r][k] = grant_oh[k][r] | (b_req[r] & (|dup_grant_v));
        end else begin : g_direct_sel
          assign b_sel[b * NREQ + r][k] = grant_oh[k][r];
        end
      end
    end
  end

  logic [NREQ-1:K] bank_not_full;
  for (genvar r = K; r < NREQ; r++) begin : g_bnf
    logic [NBANK-1:0] bnf_b;
    for (genvar b = 0; b < NBANK; b++) begin : g_bnf_b
      assign bnf_b[b] = b_req_hi[b][r] & !pfull_hi[b][r - 1];
    end
    assign bank_not_full[r] = |bnf_b;
  end

  for (genvar r = 0; r < NREQ; r++) begin : g_out
    localparam int J0  = dup_base(r);
    localparam int NJ  = r - J0;
    localparam int OFF = dup_offset(r);
    for (genvar b = 0; b < NBANK; b++) begin : g_ob
      assign rd_sel[r][b*K +: K] = b_sel[b * NREQ + r];
    end
    if (r < K) begin : g_ok_lo
      assign req_ok[r] = 1'b1;
    end else if (NJ > 0) begin : g_ok_dup
      logic [NJ-1:0] dup_ok_v;
      for (genvar m = 0; m < NJ; m++) begin : g_dok
        if ((J0 + m) < K) begin : g_dok_lo
          assign dup_ok_v[m] = pre_dup_cmp[OFF + m];
        end else begin : g_dok_hi
          assign dup_ok_v[m] = pre_dup_cmp[OFF + m] & bank_not_full[J0 + m];
        end
      end
      assign req_ok[r] = !req_valid[r] | bank_not_full[r] | (|dup_ok_v);
    end else begin : g_ok_nodup
      assign req_ok[r] = !req_valid[r] | bank_not_full[r];
    end
  end

endmodule

`default_nettype wire
