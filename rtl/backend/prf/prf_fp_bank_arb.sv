// Ref: back-end/Exu/Exu.cpp  Exu::ready (EXP-121 flagship RR-stage 2-Bank x 4R/bank FP PRF bank arbiter)
`default_nettype none

// Pure combinational same-uop dedup + per-bank top-4 arbiter for banked FP PRF (10R -> 2B x 4R).
// Instantiated inside prf (RR stage, t=0 launch from pure FFs in u_iss_rr/u_wb_pipe, parallel to INT u_bank_arb)
// so ISS->RR (u_isu -> u_iss_rr) carries zero FP bank-arb/CAM delay.
// Fixed static priority order (lowest index = highest priority, exact match to Exu::ready()):
//   0..2 : FP0 (Port 13) src1, src2, src3  (uop_grp 0, 3 same-uop comps; r < 4 -> NEVER cancels!)
//   3..5 : FP1 (Port 14) src1, src2, src3  (uop_grp 1, 3 same-uop comps; r=3 always ok)
//   6..7 : FP2 (Port 15) src1, src2        (uop_grp 2, 1 same-uop comp; dead fsrc3 pruned!)
//   8    : STD0 (Port 11) src2             (uop_grp 3, 0 comps)
//   9    : STD1 (Port 12) src2             (uop_grp 4, 0 comps)
// Total comparators: 7 (zero cross-uop CAM). Zero-XOR monotonic thermometer Sklansky prefix tree (K=4).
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
  parameter bit PRE_DUP  = 1'b0,
  parameter int N_DUP_W  = 7
) (
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: req_valid[K-1:0], upper dup_req_valid, PRE_DUP ports selective
  input  logic [NREQ-1:0]             req_valid,
  // Pure-FF pre-bypass valid for same-uop dedup: when req_valid[r]==1 & preg[j]==preg[r], WB/FDIV
  // bypass hits match identically on j and r, so dup_cmp runs at t=0 in parallel with bypass CAM.
  input  logic [NREQ-1:0]             dup_req_valid,
  input  logic [NBANK-1:0][NREQ-1:0]  pre_b_req,
  input  logic [NBANK-1:0][NREQ-1:0]  pre_is_unique,
  input  logic [N_DUP_W-1:0]          pre_dup_cmp,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [FP_W-1:0]             req_preg   [NREQ],
  output logic [NBANK*K*ROW_LO_N-1:0] bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0] bank_rd_hi,
  output logic [NBANK*K-1:0]          rd_sel     [NREQ],
  output logic [NREQ-1:0]             req_ok
);

  localparam int ROW_2D_W = ROW_HI_N + ROW_LO_N;

  // Same-uop dedup group base: {0,1,2} FP0, {3,4,5} FP1, {6,7} FP2, {8} STD0, {9} STD1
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

  localparam int N_DUP_COMP = dup_offset(NREQ);  // 3 + 3 + 1 = 7 for NREQ=10
  localparam int DUP_W      = (N_DUP_COMP > 0) ? N_DUP_COMP : 1;

  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];
  logic [DUP_W-1:0]    dup_cmp;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: bypassed when PRE_DUP == 1
  logic [NREQ-1:0]     no_dup;
  /* verilator lint_on UNUSEDSIGNAL */

  if (N_DUP_COMP == 0) begin : g_no_dup_cmp
    assign dup_cmp[0] = 1'b0;
  end

  for (genvar r = 0; r < NREQ; r++) begin : g_pre
    localparam int J0  = dup_base(r);
    localparam int NJ  = r - J0;
    localparam int OFF = dup_offset(r);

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

    if (NJ > 0) begin : g_dup
      if (PRE_DUP && (N_DUP_COMP == N_DUP_W)) begin : g_pre_dup
        assign dup_cmp[OFF +: NJ] = pre_dup_cmp[OFF +: NJ];
      end else begin : g_cmp_dup
        for (genvar m = 0; m < NJ; m++) begin : g_cmp
          assign dup_cmp[OFF + m] = dup_req_valid[J0 + m] && (req_preg[J0 + m] == req_preg[r]);
        end
      end
      assign no_dup[r] = !(|dup_cmp[OFF +: NJ]);
    end else begin : g_nodup
      assign no_dup[r] = 1'b1;
    end
  end

  logic [K-1:0] b_sel [NBANK * NREQ];

  // Zero-XOR monotonic thermometer prefix tree for K == 4
  if ((K == 4) && (NREQ > K)) begin : g_therm4
    localparam int NP     = NREQ - 1;
    localparam int STAGES = (NP > 1) ? $clog2(NP) : 0;

    logic [NREQ-1:K] b_req_hi [NBANK];
    logic [NP-1:K-1] pfull_hi [NBANK];

    for (genvar b = 0; b < NBANK; b++) begin : g_bank
      /* verilator lint_off UNUSEDSIGNAL */   // waiver: r=0,3 (NJ=0, r<K) use is_unique directly
      logic [NREQ-1:0] b_req;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [NREQ-1:0] is_unique;
      logic [NP-1:0]   p1 [STAGES + 1];
      logic [NP-1:0]   p2 [STAGES + 1];
      logic [NP-1:0]   p3 [STAGES + 1];
      logic [NP-1:0]   p4 [STAGES + 1];
      logic [NREQ-1:0] grant_oh [K];

      for (genvar r = 0; r < NREQ; r++) begin : g_breq
        if (PRE_DUP) begin : g_pre_b
          assign b_req[r]     = pre_b_req[b][r];
          assign is_unique[r] = pre_is_unique[b][r];
        end else begin : g_dec_b
          logic b_hit_r, uniq_pre_r;
          assign b_hit_r      = (req_preg[r][BANK_W-1:0] == BANK_W'(b));
          assign uniq_pre_r   = b_hit_r && no_dup[r];
          assign b_req[r]     = req_valid[r] && b_hit_r;
          assign is_unique[r] = req_valid[r] && uniq_pre_r;
        end
      end
      assign b_req_hi[b] = b_req[NREQ-1:K];

      if (NREQ == 10) begin : g_blk10
        // 3-block compressed zero-XOR thermometer tree (G0=0..2, G1=3..5, G2=6..8):
        //   Stage 1: G0/G1/G2 (max 3 each) + P01/P34/P67
        //   Stage 2: P05 = G0(+)G1, P12 = G1(+)G2, p[3..4]
        //   Stage 3: p[6..8] (P08 = G0(+)P12 in parallel with P06/P07 -> 3 stages vs 4 Sklansky!)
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

        assign p1[STAGES][0] = is_unique[0];
        assign p2[STAGES][0] = 1'b0;
        assign p3[STAGES][0] = 1'b0;
        assign p4[STAGES][0] = 1'b0;

        assign p1[STAGES][1] = p01_1;
        assign p2[STAGES][1] = p01_2;
        assign p3[STAGES][1] = 1'b0;
        assign p4[STAGES][1] = 1'b0;

        assign p1[STAGES][2] = g0_1;
        assign p2[STAGES][2] = g0_2;
        assign p3[STAGES][2] = g0_3;
        assign p4[STAGES][2] = 1'b0;

        assign p1[STAGES][3] = g0_1 | is_unique[3];
        assign p2[STAGES][3] = g0_2 | (g0_1 & is_unique[3]);
        assign p3[STAGES][3] = g0_3 | (g0_2 & is_unique[3]);
        assign p4[STAGES][3] = g0_3 & is_unique[3];

        assign p1[STAGES][4] = g0_1 | p34_1;
        assign p2[STAGES][4] = g0_2 | p34_2 | (g0_1 & p34_1);
        assign p3[STAGES][4] = g0_3 | (g0_2 & p34_1) | (g0_1 & p34_2);
        assign p4[STAGES][4] = (g0_3 & p34_1) | (g0_2 & p34_2);

        assign p1[STAGES][5] = p05_1;
        assign p2[STAGES][5] = p05_2;
        assign p3[STAGES][5] = p05_3;
        assign p4[STAGES][5] = p05_4;

        assign p1[STAGES][6] = p05_1 | is_unique[6];
        assign p2[STAGES][6] = p05_2 | (p05_1 & is_unique[6]);
        assign p3[STAGES][6] = p05_3 | (p05_2 & is_unique[6]);
        assign p4[STAGES][6] = p05_4 | (p05_3 & is_unique[6]);

        assign p1[STAGES][7] = p05_1 | p67_1;
        assign p2[STAGES][7] = p05_2 | p67_2 | (p05_1 & p67_1);
        assign p3[STAGES][7] = p05_3 | (p05_2 & p67_1) | (p05_1 & p67_2);
        assign p4[STAGES][7] = p05_4 | (p05_3 & p67_1) | (p05_2 & p67_2);

        assign p1[STAGES][8] = g0_1 | p12_1;
        assign p2[STAGES][8] = g0_2 | p12_2 | (g0_1 & p12_1);
        assign p3[STAGES][8] = g0_3 | p12_3 | (g0_2 & p12_1) | (g0_1 & p12_2);
        assign p4[STAGES][8] = p12_4 | (g0_3 & p12_1) | (g0_2 & p12_2) | (g0_1 & p12_3);

        for (genvar s = 0; s < STAGES; s++) begin : g_unused_s
          assign p1[s] = '0;
          assign p2[s] = '0;
          assign p3[s] = '0;
          assign p4[s] = '0;
        end
      end else begin : g_sklansky
        assign p1[0] = is_unique[NP-1:0];
        assign p2[0] = '0;
        assign p3[0] = '0;
        assign p4[0] = '0;

        for (genvar s = 0; s < STAGES; s++) begin : g_stage
          localparam int HALF = 1 << s;
          for (genvar r = 0; r < NP; r++) begin : g_elem
            if ((r & HALF) != 0) begin : g_comb
              localparam int L = (r & ~(HALF - 1)) - 1;
              assign p1[s + 1][r] = p1[s][L] | p1[s][r];
              assign p2[s + 1][r] = p2[s][L] | p2[s][r] | (p1[s][L] & p1[s][r]);
              assign p3[s + 1][r] = p3[s][L] | p3[s][r] | (p2[s][L] & p1[s][r]) | (p1[s][L] & p2[s][r]);
              assign p4[s + 1][r] = p4[s][L] | p4[s][r]
                                  | (p3[s][L] & p1[s][r])
                                  | (p2[s][L] & p2[s][r])
                                  | (p1[s][L] & p3[s][r]);
            end else begin : g_pass
              assign p1[s + 1][r] = p1[s][r];
              assign p2[s + 1][r] = p2[s][r];
              assign p3[s + 1][r] = p3[s][r];
              assign p4[s + 1][r] = p4[s][r];
            end
          end
        end
      end

      assign pfull_hi[b] = p4[STAGES][NP-1:K-1];

      for (genvar r = 0; r < NREQ; r++) begin : g_pick4
        if (r == 0) begin : g_r0
          assign grant_oh[0][0] = is_unique[0];
          assign grant_oh[1][0] = 1'b0;
          assign grant_oh[2][0] = 1'b0;
          assign grant_oh[3][0] = 1'b0;
        end else begin : g_rn
          assign grant_oh[0][r] = is_unique[r] & ~p1[STAGES][r - 1];
          assign grant_oh[1][r] = is_unique[r] &  p1[STAGES][r - 1] & ~p2[STAGES][r - 1];
          assign grant_oh[2][r] = is_unique[r] &  p2[STAGES][r - 1] & ~p3[STAGES][r - 1];
          assign grant_oh[3][r] = is_unique[r] &  p3[STAGES][r - 1] & ~p4[STAGES][r - 1];
        end
      end

      for (genvar k = 0; k < K; k++) begin : g_addr
        logic [ROW_2D_W-1:0] rd_2d_oh;
        if (NREQ == 10) begin : g_addr10
          // Arrival-ordered 2-level inverting root: r=0..7 fold via AOI22 -> NAND4 -> INV into fanout-1
          // dont_touch early_n, while late r=8..9 (STD0/1) enter via AOI22 -> root NAND2 (2 lv total).
          (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
          logic [ROW_2D_W-1:0] p_n [4];
          logic [ROW_2D_W-1:0] p89_n;
          for (genvar j = 0; j < 4; j++) begin : g_p
            assign p_n[j] = ~((row_2d_oh[2*j]     & {ROW_2D_W{grant_oh[k][2*j]}}) |
                              (row_2d_oh[2*j + 1] & {ROW_2D_W{grant_oh[k][2*j + 1]}}));
          end
          assign early_n  = (p_n[0] & p_n[1]) & (p_n[2] & p_n[3]);
          assign p89_n    = ~((row_2d_oh[8] & {ROW_2D_W{grant_oh[k][8]}}) |
                              (row_2d_oh[9] & {ROW_2D_W{grant_oh[k][9]}}));
          assign rd_2d_oh = ~(early_n & p89_n);
        end else begin : g_addr_gen
          ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
            .sel  (grant_oh[k]),
            .data (row_2d_oh),
            .out  (rd_2d_oh)
          );
        end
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
              assign dup_grant_v[m] = dup_cmp[OFF + m] & grant_oh[k][J0 + m];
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
            assign dup_ok_v[m] = dup_cmp[OFF + m];
          end else begin : g_dok_hi
            assign dup_ok_v[m] = dup_cmp[OFF + m] & bank_not_full[J0 + m];
          end
        end
        assign req_ok[r] = !req_valid[r] | bank_not_full[r] | (|dup_ok_v);
      end else begin : g_ok_nodup
        assign req_ok[r] = !req_valid[r] | bank_not_full[r];
      end
    end
  end else begin : g_gen
    for (genvar b = 0; b < NBANK; b++) begin : g_bank
      /* verilator lint_off UNUSEDSIGNAL */   // waiver: r=0,3 (NJ=0, r<K) use uniq_pre_r directly
      logic [NREQ-1:0] b_req;
      /* verilator lint_on UNUSEDSIGNAL */
      logic [NREQ-1:0] is_unique;
      logic [NREQ-1:0] grant_oh [K];
      /* verilator lint_off UNUSEDSIGNAL */
      logic [K-1:0]    grant_v;
      /* verilator lint_on UNUSEDSIGNAL */

      for (genvar r = 0; r < NREQ; r++) begin : g_breq
        if (PRE_DUP) begin : g_pre_b
          assign b_req[r]     = pre_b_req[b][r];
          assign is_unique[r] = pre_is_unique[b][r];
        end else begin : g_dec_b
          logic b_hit_r, uniq_pre_r;
          assign b_hit_r      = (req_preg[r][BANK_W-1:0] == BANK_W'(b));
          assign uniq_pre_r   = b_hit_r && no_dup[r];
          assign b_req[r]     = req_valid[r] && b_hit_r;
          assign is_unique[r] = req_valid[r] && uniq_pre_r;
        end
      end

      ttg_pick_k #(.N(NREQ), .K(K)) u_pick (
        .req     (is_unique),
        .pick_oh (grant_oh),
        .valid   (grant_v)
      );

      for (genvar k = 0; k < K; k++) begin : g_addr
        logic [ROW_2D_W-1:0] rd_2d_oh;
        if (NREQ == 10) begin : g_addr10
          // Arrival-ordered 2-level inverting root: r=0..7 fold via AOI22 -> NAND4 -> INV into fanout-1
          // dont_touch early_n, while late r=8..9 (STD0/1) enter via AOI22 -> root NAND2 (2 lv total).
          (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
          logic [ROW_2D_W-1:0] p_n [4];
          logic [ROW_2D_W-1:0] p89_n;
          for (genvar j = 0; j < 4; j++) begin : g_p
            assign p_n[j] = ~((row_2d_oh[2*j]     & {ROW_2D_W{grant_oh[k][2*j]}}) |
                              (row_2d_oh[2*j + 1] & {ROW_2D_W{grant_oh[k][2*j + 1]}}));
          end
          assign early_n  = (p_n[0] & p_n[1]) & (p_n[2] & p_n[3]);
          assign p89_n    = ~((row_2d_oh[8] & {ROW_2D_W{grant_oh[k][8]}}) |
                              (row_2d_oh[9] & {ROW_2D_W{grant_oh[k][9]}}));
          assign rd_2d_oh = ~(early_n & p89_n);
        end else begin : g_addr_gen
          ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
            .sel  (grant_oh[k]),
            .data (row_2d_oh),
            .out  (rd_2d_oh)
          );
        end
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
              assign dup_grant_v[m] = dup_cmp[OFF + m] & grant_oh[k][J0 + m];
            end
            assign b_sel[b * NREQ + r][k] = grant_oh[k][r] | (b_req[r] & (|dup_grant_v));
          end else begin : g_direct_sel
            assign b_sel[b * NREQ + r][k] = grant_oh[k][r];
          end
        end
      end
    end

    for (genvar r = 0; r < NREQ; r++) begin : g_out
      for (genvar b = 0; b < NBANK; b++) begin : g_ob
        assign rd_sel[r][b*K +: K] = b_sel[b * NREQ + r];
      end
      assign req_ok[r] = !req_valid[r] || (|rd_sel[r]);
    end
  end

endmodule

`default_nettype wire
