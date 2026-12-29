// Ref: back-end/Exu/Exu.cpp  Exu::ready (RR-stage 4-Bank x 4R/bank INT PRF bank arbiter, Wave 4E Rec-F + Wave 8 W8-D)
`default_nettype none

// Pure combinational partitioned low-depth dedup + per-bank top-K arbiter for banked INT PRF.
// Requestors 0..NREQ-1 are ordered in fixed static priority (lowest index = highest priority):
//   - 0 .. PAIR_N-1           : dual-source ALU/BRU pairs {2*k, 2*k+1} (same-uop src1==src2 only, 0 cross-uop CAM)
//   - PAIR_N .. PAIR_N+AGU_N-1: intra-AGU dedup group (collapses sp/base bursts; max 4-way OR for AGU_N=5)
//   - PAIR_N+AGU_N .. NREQ-1  : intra-STD dedup group (1 comparator for STD_N=2)
// Wave 8 W8-D:
//   - Restructures K==4 split thermometer tree (c03 + m_alu + m_tail) using exact 6b row-only pair0/1
//     identities (c01_p1 = b_req[0]|b_req[1] pure FF, c01_p2 = b_req[0]&b_req[1]&~pair0_row_eq), cutting
//     late Port 4/5 pair_eq prefix depth from 5 -> 3 stages (7/9 Wave 7 C4 paths).
//   - Uses 6b row-only AGU dedup (agu_row_eq) gated directly by pure-FF b_req inside each bank,
//     removing bank bits [1:0] from AGU dedup without touching iss_rr_reg.
//   - Balances 19:1 row-onehot mux (g_addr) into 4 fanout-1 chunks (dont_touch) to block DC serial folding.
module prf_bank_arb import ttg_cfg_pkg::*; #(
  parameter int NREQ     = 19,
  parameter int NBANK    = PRF_BANK_NUM,
  parameter int K        = PRF_BANK_RD_PORTS,
  parameter int PAIR_N   = 2 * ALU_NUM,
  parameter int AGU_N    = LSU_AGU_COUNT,
  parameter int INT_W    = $clog2(PRF_NUM),
  parameter int BANK_W   = $clog2(NBANK),
  parameter int ROW_W    = INT_W - BANK_W,
  parameter int ROW_LO_W = ROW_W / 2,
  parameter int ROW_HI_W = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N = 1 << ROW_LO_W,
  parameter int ROW_HI_N = 1 << ROW_HI_W,
  parameter bit PRE_DEC  = 1'b0,
  parameter int N_PAIRS  = (PAIR_N > 1) ? (PAIR_N / 2) : 1,
  parameter logic [N_PAIRS-1:0] PRE_PAIR_MASK = {N_PAIRS{1'b1}},
  parameter bit PRE_AGU_EQ = 1'b0,
  parameter bit PRE_STD_EQ = 1'b0,
  parameter bit PRE_B_UNIQ = 1'b0,
  parameter int N_AGU_EQ   = (AGU_N > 1) ? (AGU_N * (AGU_N - 1) / 2) : 1
) (
  input  logic [NREQ-1:0]             req_valid,
  input  logic [INT_W-1:0]            req_preg   [NREQ],
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: used selectively under PRE_DEC / PRE_*_EQ / PRE_B_UNIQ
  input  logic [NREQ-1:0][NBANK-1:0]  req_bank_oh,
  input  logic [N_PAIRS-1:0]          pair_eq,
  input  logic [N_AGU_EQ-1:0]         pre_agu_row_eq,
  input  logic                        pre_std_eq,
  input  logic [NBANK-1:0][NREQ-1:PAIR_N] pre_int_b_uniq,
  input  logic [NBANK-1:0][N_PAIRS-1:0]   pre_int_pr_p1,
  input  logic [NBANK-1:0][N_PAIRS-1:0]   pre_int_pr_p2,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NBANK*K*ROW_LO_N-1:0] bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0] bank_rd_hi,
  output logic [NBANK*K*NREQ-1:0]     bank_rd_grant,
  output logic [NBANK*K-1:0]          rd_sel     [NREQ],
  output logic [NREQ-1:0]             req_ok
);

  localparam int ROW_2D_W = ROW_HI_N + ROW_LO_N;
  localparam int AGU_BASE = PAIR_N;
  localparam int STD_BASE = PAIR_N + AGU_N;

  function automatic int dup_base(int r);
    if (r < PAIR_N)   return (r & ~1);
    if (r < STD_BASE) return AGU_BASE;
    return STD_BASE;
  endfunction

  function automatic int dup_offset(int r);
    int off = 0;
    for (int i = 0; i < r; i++) off += (i - dup_base(i));
    return off;
  endfunction

  localparam int N_DUP_COMP = dup_offset(NREQ);
  localparam int N_DUP_W    = (N_DUP_COMP > 0) ? N_DUP_COMP : 1;

  // Parallel t=0 2D row pre-decode and partitioned low-depth dedup (17 comps for 19R/12P/5AGU)
  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];
  logic [N_DUP_W-1:0]  dup_cmp;
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: PRE_DEC bank-local g_u_p0/p1/agu bypass global no_dup[1,3,13..16]
  logic [NREQ-1:0]     no_dup;
  /* verilator lint_on UNUSEDSIGNAL */

  // Shared 6-bit row-only equality for Port 4/5 pairs and intra-AGU dedup (no bank bits [1:0] on compare)
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: read selectively under PRE_DEC / K==4
  logic                pair0_row_eq, pair1_row_eq;
  logic [N_AGU_EQ-1:0] agu_row_eq;
  /* verilator lint_on UNUSEDSIGNAL */
  if (PAIR_N >= 2) begin : g_p0_eq
    if (PRE_DEC && PRE_PAIR_MASK[0]) begin : g_pre
      assign pair0_row_eq = pair_eq[0];
    end else begin : g_cmp
      assign pair0_row_eq = (req_preg[0][INT_W-1:BANK_W] == req_preg[1][INT_W-1:BANK_W]);
    end
  end else begin : g_p0_eq_z
    assign pair0_row_eq = 1'b0;
  end
  if (PAIR_N >= 4) begin : g_p1_eq
    if (PRE_DEC && PRE_PAIR_MASK[1]) begin : g_pre
      assign pair1_row_eq = pair_eq[1];
    end else begin : g_cmp
      assign pair1_row_eq = (req_preg[2][INT_W-1:BANK_W] == req_preg[3][INT_W-1:BANK_W]);
    end
  end else begin : g_p1_eq_z
    assign pair1_row_eq = 1'b0;
  end
  if (AGU_N > 1) begin : g_agu_row
    if (PRE_DEC && PRE_AGU_EQ) begin : g_pre
      assign agu_row_eq = pre_agu_row_eq;
    end else begin : g_cmp
      for (genvar a = 1; a < AGU_N; a++) begin : g_a
        localparam int A_OFF = a * (a - 1) / 2;
        for (genvar m = 0; m < a; m++) begin : g_m
          assign agu_row_eq[A_OFF + m] =
            (req_preg[AGU_BASE + m][INT_W-1:BANK_W] == req_preg[AGU_BASE + a][INT_W-1:BANK_W]);
        end
      end
    end
  end else begin : g_agu_row_z
    assign agu_row_eq[0] = 1'b0;
  end

  if (N_DUP_COMP == 0) begin : g_no_dup_cmp
    assign dup_cmp[0] = 1'b0;
  end

  for (genvar r = 0; r < NREQ; r++) begin : g_pre
    localparam int J0  = dup_base(r);
    localparam int NJ  = r - J0;
    localparam int OFF = dup_offset(r);

    logic [ROW_LO_W-1:0] r_lo;
    logic [ROW_HI_W-1:0] r_hi;
    assign r_lo = req_preg[r][BANK_W +: ROW_LO_W];
    assign r_hi = req_preg[r][BANK_W + ROW_LO_W +: ROW_HI_W];
    assign row_2d_oh[r] = {ROW_HI_N'(1) << r_hi, ROW_LO_N'(1) << r_lo};

    if (NJ > 0) begin : g_dup
      if (PRE_DEC && (r < PAIR_N) && PRE_PAIR_MASK[r / 2]) begin : g_pair_pre
        assign dup_cmp[OFF] = req_valid[J0] & pair_eq[r / 2];
      end else if (PRE_DEC && (r == 1)) begin : g_pair0_row
        assign dup_cmp[OFF] = req_valid[0] & (|(req_bank_oh[0] & req_bank_oh[1])) & pair0_row_eq;
      end else if (PRE_DEC && (r == 3)) begin : g_pair1_row
        assign dup_cmp[OFF] = req_valid[2] & (|(req_bank_oh[2] & req_bank_oh[3])) & pair1_row_eq;
      end else if (PRE_DEC && (r >= AGU_BASE) && (r < STD_BASE)) begin : g_agu_cmp
        localparam int A       = r - AGU_BASE;
        localparam int AGU_OFF = A * (A - 1) / 2;
        for (genvar m = 0; m < NJ; m++) begin : g_cmp
          assign dup_cmp[OFF + m] = req_valid[J0 + m] &
            (|(req_bank_oh[J0 + m] & req_bank_oh[r])) & agu_row_eq[AGU_OFF + m];
        end
      end else if (PRE_DEC && PRE_STD_EQ && (r == STD_BASE + 1) && (NJ == 1)) begin : g_std_pre
        assign dup_cmp[OFF] = req_valid[J0] & pre_std_eq;
      end else begin : g_cmp_all
        for (genvar m = 0; m < NJ; m++) begin : g_cmp
          assign dup_cmp[OFF + m] = req_valid[J0 + m] && (req_preg[J0 + m] == req_preg[r]);
        end
      end
      assign no_dup[r] = !(|dup_cmp[OFF +: NJ]);
    end else begin : g_nodup
      assign no_dup[r] = 1'b1;
    end
  end

  logic [K-1:0] b_sel [NBANK * NREQ];

  // For K == 3 or K == 4, use a monotonic thermometer Sklansky prefix tree (zero XOR/XNOR gates) and drive
  // req_ok directly from bank full flag + same-group leader bank_not_full (valid by prefix monotonicity).
  if ((K == 3 || K == 4) && (NREQ > K)) begin : g_therm
    localparam int NP     = NREQ - 1;   // exclusive prefix counts only read indices 0 .. NREQ-2
    localparam int STAGES = (NP > 1) ? $clog2(NP) : 0;

    logic [NREQ-1:K]   b_req_hi  [NBANK];
    logic [NP-1:K-1]   pfull_hi  [NBANK];

    for (genvar b = 0; b < NBANK; b++) begin : g_bank
      logic [NREQ-1:0] b_req, is_unique;
      logic [NP-1:0]   p1 [STAGES + 1];
      logic [NP-1:0]   p2 [STAGES + 1];
      logic [NP-1:0]   p3 [STAGES + 1];
      logic [NREQ-1:0] grant_oh [K];

      for (genvar r = 0; r < NREQ; r++) begin : g_breq
        if (PRE_DEC) begin : g_breq_pre
          assign b_req[r] = req_valid[r] & req_bank_oh[r][b];
        end else begin : g_breq_dec
          assign b_req[r] = req_valid[r] && (req_preg[r][BANK_W-1:0] == BANK_W'(b));
        end
      end
      // Bank-local is_unique: under PRE_B_UNIQ, AGU & STD launch from pure FFs at t=0 (0 gates!).
      for (genvar r = 0; r < NREQ; r++) begin : g_uniq
        if (PRE_DEC && PRE_B_UNIQ && (r >= PAIR_N)) begin : g_u_pre
          assign is_unique[r] = pre_int_b_uniq[b][r];
        end else if (PRE_DEC && (r == 1) && !PRE_PAIR_MASK[0] && (PAIR_N >= 2)) begin : g_u_p0
          assign is_unique[r] = b_req[1] & ~(b_req[0] & pair0_row_eq);
        end else if (PRE_DEC && (r == 3) && !PRE_PAIR_MASK[1] && (PAIR_N >= 4)) begin : g_u_p1
          assign is_unique[r] = b_req[3] & ~(b_req[2] & pair1_row_eq);
        end else if (PRE_DEC && (r > AGU_BASE) && (r < STD_BASE)) begin : g_u_agu
          localparam int A       = r - AGU_BASE;
          localparam int AGU_OFF = A * (A - 1) / 2;
          logic [A-1:0] agu_b_dup;
          for (genvar m = 0; m < A; m++) begin : g_m
            assign agu_b_dup[m] = b_req[AGU_BASE + m] & agu_row_eq[AGU_OFF + m];
          end
          assign is_unique[r] = b_req[r] & ~(|agu_b_dup);
        end else begin : g_u_std
          assign is_unique[r] = b_req[r] && no_dup[r];
        end
      end
      assign b_req_hi[b] = b_req[NREQ-1:K];

      assign p1[0] = is_unique[NP-1:0];
      assign p2[0] = '0;
      assign p3[0] = '0;

      if ((K == 4) && (PAIR_N == 12) && (PAIR_N < NP) && PRE_DEC && (&PRE_PAIR_MASK)) begin : g_k4_pair4
        // Balanced 4-stage pair-compressed thermometer prefix tree (all 6 pair_eq[5:0] are pure FFs):
        //   Stage 0: 6 pairs P[0..5] directly from pure-FF b_req/pair_eq (1-2 gates, zero is_unique delay).
        //   Stages 1..3: Q0..Q2 -> H03/Q12 -> tot_0_11 & all p[0..11] in <=3 combine stages, parallel with
        //                3-stage tail Sklansky prefix tp[0..5] for r=12..17 (AGU/STD).
        //   Stage 4: single combine tot_0_11 (+) tp[0..5] -> p[12..17] (saves 1 full thermometer stage vs split).
        localparam int TAIL_NP = NP - PAIR_N;
        localparam int TAIL_ST = (TAIL_NP > 1) ? $clog2(TAIL_NP) : 0;

        logic [5:0]         pr_p1, pr_p2;
        logic               q0_1, q0_2, q0_3, q0_4;
        logic               q1_1, q1_2, q1_3, q1_4;
        logic               q2_1, q2_2, q2_3, q2_4;
        logic               p410_1, p410_2, p410_3;
        logic               h02_1, h02_2, h02_3, h02_4;
        logic               h03_1, h03_2, h03_3, h03_4;
        logic               q12_1, q12_2, q12_3, q12_4;
        logic               a1_tot, a2_tot, a3_tot, a4_tot;
        logic [TAIL_NP-1:0] tp1 [TAIL_ST + 1], tp2 [TAIL_ST + 1], tp3 [TAIL_ST + 1], tp4 [TAIL_ST + 1];
        logic [NP-1:0]      p4_fin;

        for (genvar kp = 0; kp < 6; kp++) begin : g_pr
          if (PRE_B_UNIQ) begin : g_pr_pre
            assign pr_p1[kp] = pre_int_pr_p1[b][kp];
            assign pr_p2[kp] = pre_int_pr_p2[b][kp];
          end else begin : g_pr_dec
            assign pr_p1[kp] = b_req[2 * kp] | b_req[2 * kp + 1];
            assign pr_p2[kp] = b_req[2 * kp] & b_req[2 * kp + 1] & ~pair_eq[kp];
          end
        end

        // Stage 1: quads Q0(0..3), Q1(4..7), Q2(8..11) + P4_10(8..10)
        assign q0_1 = pr_p1[0] | pr_p1[1];
        assign q0_2 = pr_p2[0] | pr_p2[1] | (pr_p1[0] & pr_p1[1]);
        assign q0_3 = (pr_p2[0] & pr_p1[1]) | (pr_p1[0] & pr_p2[1]);
        assign q0_4 = pr_p2[0] & pr_p2[1];

        assign q1_1 = pr_p1[2] | pr_p1[3];
        assign q1_2 = pr_p2[2] | pr_p2[3] | (pr_p1[2] & pr_p1[3]);
        assign q1_3 = (pr_p2[2] & pr_p1[3]) | (pr_p1[2] & pr_p2[3]);
        assign q1_4 = pr_p2[2] & pr_p2[3];

        assign q2_1 = pr_p1[4] | pr_p1[5];
        assign q2_2 = pr_p2[4] | pr_p2[5] | (pr_p1[4] & pr_p1[5]);
        assign q2_3 = (pr_p2[4] & pr_p1[5]) | (pr_p1[4] & pr_p2[5]);
        assign q2_4 = pr_p2[4] & pr_p2[5];

        assign p410_1 = pr_p1[4] | b_req[10];
        assign p410_2 = pr_p2[4] | (pr_p1[4] & b_req[10]);
        assign p410_3 = pr_p2[4] & b_req[10];

        // Stage 2: H02(0..5), H03(0..7), Q12(4..11)
        assign h02_1 = q0_1 | pr_p1[2];
        assign h02_2 = q0_2 | pr_p2[2] | (q0_1 & pr_p1[2]);
        assign h02_3 = q0_3 | (q0_2 & pr_p1[2]) | (q0_1 & pr_p2[2]);
        assign h02_4 = q0_4 | (q0_3 & pr_p1[2]) | (q0_2 & pr_p2[2]);

        assign h03_1 = q0_1 | q1_1;
        assign h03_2 = q0_2 | q1_2 | (q0_1 & q1_1);
        assign h03_3 = q0_3 | q1_3 | (q0_2 & q1_1) | (q0_1 & q1_2);
        assign h03_4 = q0_4 | q1_4 | (q0_3 & q1_1) | (q0_2 & q1_2) | (q0_1 & q1_3);

        assign q12_1 = q1_1 | q2_1;
        assign q12_2 = q1_2 | q2_2 | (q1_1 & q2_1);
        assign q12_3 = q1_3 | q2_3 | (q1_2 & q2_1) | (q1_1 & q2_2);
        assign q12_4 = q1_4 | q2_4 | (q1_3 & q2_1) | (q1_2 & q2_2) | (q1_1 & q2_3);

        // Stage 3: tot_0_11 = Q0 (+) Q12, plus exact prefix outputs p[0..11]
        assign a1_tot = q0_1 | q12_1;
        assign a2_tot = q0_2 | q12_2 | (q0_1 & q12_1);
        assign a3_tot = q0_3 | q12_3 | (q0_2 & q12_1) | (q0_1 & q12_2);
        assign a4_tot = q0_4 | q12_4 | (q0_3 & q12_1) | (q0_2 & q12_2) | (q0_1 & q12_3);

        assign p1[STAGES][0] = b_req[0];
        assign p2[STAGES][0] = 1'b0;
        assign p3[STAGES][0] = 1'b0;
        assign p4_fin[0]     = 1'b0;

        assign p1[STAGES][1] = pr_p1[0];
        assign p2[STAGES][1] = pr_p2[0];
        assign p3[STAGES][1] = 1'b0;
        assign p4_fin[1]     = 1'b0;

        assign p1[STAGES][2] = pr_p1[0] | b_req[2];
        assign p2[STAGES][2] = pr_p2[0] | (pr_p1[0] & b_req[2]);
        assign p3[STAGES][2] = pr_p2[0] & b_req[2];
        assign p4_fin[2]     = 1'b0;

        assign p1[STAGES][3] = q0_1;
        assign p2[STAGES][3] = q0_2;
        assign p3[STAGES][3] = q0_3;
        assign p4_fin[3]     = q0_4;

        assign p1[STAGES][4] = q0_1 | b_req[4];
        assign p2[STAGES][4] = q0_2 | (q0_1 & b_req[4]);
        assign p3[STAGES][4] = q0_3 | (q0_2 & b_req[4]);
        assign p4_fin[4]     = q0_4 | (q0_3 & b_req[4]);

        assign p1[STAGES][5] = h02_1;
        assign p2[STAGES][5] = h02_2;
        assign p3[STAGES][5] = h02_3;
        assign p4_fin[5]     = h02_4;

        assign p1[STAGES][6] = h02_1 | b_req[6];
        assign p2[STAGES][6] = h02_2 | (h02_1 & b_req[6]);
        assign p3[STAGES][6] = h02_3 | (h02_2 & b_req[6]);
        assign p4_fin[6]     = h02_4 | (h02_3 & b_req[6]);

        assign p1[STAGES][7] = h03_1;
        assign p2[STAGES][7] = h03_2;
        assign p3[STAGES][7] = h03_3;
        assign p4_fin[7]     = h03_4;

        assign p1[STAGES][8] = h03_1 | b_req[8];
        assign p2[STAGES][8] = h03_2 | (h03_1 & b_req[8]);
        assign p3[STAGES][8] = h03_3 | (h03_2 & b_req[8]);
        assign p4_fin[8]     = h03_4 | (h03_3 & b_req[8]);

        assign p1[STAGES][9] = h03_1 | pr_p1[4];
        assign p2[STAGES][9] = h03_2 | pr_p2[4] | (h03_1 & pr_p1[4]);
        assign p3[STAGES][9] = h03_3 | (h03_2 & pr_p1[4]) | (h03_1 & pr_p2[4]);
        assign p4_fin[9]     = h03_4 | (h03_3 & pr_p1[4]) | (h03_2 & pr_p2[4]);

        assign p1[STAGES][10] = h03_1 | p410_1;
        assign p2[STAGES][10] = h03_2 | p410_2 | (h03_1 & p410_1);
        assign p3[STAGES][10] = h03_3 | p410_3 | (h03_2 & p410_1) | (h03_1 & p410_2);
        assign p4_fin[10]     = h03_4 | (h03_3 & p410_1) | (h03_2 & p410_2) | (h03_1 & p410_3);

        assign p1[STAGES][11] = a1_tot;
        assign p2[STAGES][11] = a2_tot;
        assign p3[STAGES][11] = a3_tot;
        assign p4_fin[11]     = a4_tot;

        // Tail r=12..NP-1 (AGU/STD): for TAIL_NP==6, 3-pair compressed 2-stage tree + Stage-3 combine with tot_0_11
        if (TAIL_NP == 6) begin : g_tail6
          logic [2:0] tq1, tq2;
          logic       t01_1, t01_2, t01_3, t01_4;
          for (genvar kp = 0; kp < 3; kp++) begin : g_tp
            assign tq1[kp] = is_unique[PAIR_N + 2*kp] | is_unique[PAIR_N + 2*kp + 1];
            assign tq2[kp] = is_unique[PAIR_N + 2*kp] & is_unique[PAIR_N + 2*kp + 1];
          end
          assign t01_1 = tq1[0] | tq1[1];
          assign t01_2 = tq2[0] | tq2[1] | (tq1[0] & tq1[1]);
          assign t01_3 = (tq2[0] & tq1[1]) | (tq1[0] & tq2[1]);
          assign t01_4 = tq2[0] & tq2[1];

          assign tp1[TAIL_ST][0] = is_unique[PAIR_N + 0];
          assign tp2[TAIL_ST][0] = 1'b0;
          assign tp3[TAIL_ST][0] = 1'b0;
          assign tp4[TAIL_ST][0] = 1'b0;

          assign tp1[TAIL_ST][1] = tq1[0];
          assign tp2[TAIL_ST][1] = tq2[0];
          assign tp3[TAIL_ST][1] = 1'b0;
          assign tp4[TAIL_ST][1] = 1'b0;

          assign tp1[TAIL_ST][2] = tq1[0] | is_unique[PAIR_N + 2];
          assign tp2[TAIL_ST][2] = tq2[0] | (tq1[0] & is_unique[PAIR_N + 2]);
          assign tp3[TAIL_ST][2] = tq2[0] & is_unique[PAIR_N + 2];
          assign tp4[TAIL_ST][2] = 1'b0;

          assign tp1[TAIL_ST][3] = t01_1;
          assign tp2[TAIL_ST][3] = t01_2;
          assign tp3[TAIL_ST][3] = t01_3;
          assign tp4[TAIL_ST][3] = t01_4;

          assign tp1[TAIL_ST][4] = t01_1 | is_unique[PAIR_N + 4];
          assign tp2[TAIL_ST][4] = t01_2 | (t01_1 & is_unique[PAIR_N + 4]);
          assign tp3[TAIL_ST][4] = t01_3 | (t01_2 & is_unique[PAIR_N + 4]);
          assign tp4[TAIL_ST][4] = t01_4 | (t01_3 & is_unique[PAIR_N + 4]);

          assign tp1[TAIL_ST][5] = t01_1 | tq1[2];
          assign tp2[TAIL_ST][5] = t01_2 | tq2[2] | (t01_1 & tq1[2]);
          assign tp3[TAIL_ST][5] = t01_3 | (t01_2 & tq1[2]) | (t01_1 & tq2[2]);
          assign tp4[TAIL_ST][5] = t01_4 | (t01_3 & tq1[2]) | (t01_2 & tq2[2]);

          for (genvar s = 0; s < TAIL_ST; s++) begin : g_unused_ts
            assign tp1[s] = '0;
            assign tp2[s] = '0;
            assign tp3[s] = '0;
            assign tp4[s] = '0;
          end
        end else begin : g_tail_skl
          assign tp1[0] = is_unique[NP-1:PAIR_N];
          assign tp2[0] = '0;
          assign tp3[0] = '0;
          assign tp4[0] = '0;
          for (genvar s = 0; s < TAIL_ST; s++) begin : g_tail_s
            localparam int HALF = 1 << s;
            for (genvar r = 0; r < TAIL_NP; r++) begin : g_tail_e
              if ((r & HALF) != 0) begin : g_comb
                localparam int L = (r & ~(HALF - 1)) - 1;
                assign tp1[s + 1][r] = tp1[s][L] | tp1[s][r];
                assign tp2[s + 1][r] = tp2[s][L] | tp2[s][r] | (tp1[s][L] & tp1[s][r]);
                assign tp3[s + 1][r] = tp3[s][L] | tp3[s][r] | (tp2[s][L] & tp1[s][r]) | (tp1[s][L] & tp2[s][r]);
                assign tp4[s + 1][r] = tp4[s][L] | tp4[s][r]
                                     | (tp3[s][L] & tp1[s][r])
                                     | (tp2[s][L] & tp2[s][r])
                                     | (tp1[s][L] & tp3[s][r]);
              end else begin : g_pass
                assign tp1[s + 1][r] = tp1[s][r];
                assign tp2[s + 1][r] = tp2[s][r];
                assign tp3[s + 1][r] = tp3[s][r];
                assign tp4[s + 1][r] = tp4[s][r];
              end
            end
          end
        end

        for (genvar r = 0; r < TAIL_NP; r++) begin : g_out_t
          assign p1[STAGES][PAIR_N + r] = a1_tot | tp1[TAIL_ST][r];
          assign p2[STAGES][PAIR_N + r] = a2_tot | tp2[TAIL_ST][r] | (a1_tot & tp1[TAIL_ST][r]);
          assign p3[STAGES][PAIR_N + r] = a3_tot | tp3[TAIL_ST][r]
                                        | (a2_tot & tp1[TAIL_ST][r]) | (a1_tot & tp2[TAIL_ST][r]);
          assign p4_fin[PAIR_N + r]     = a4_tot | tp4[TAIL_ST][r]
                                        | (a3_tot & tp1[TAIL_ST][r])
                                        | (a2_tot & tp2[TAIL_ST][r])
                                        | (a1_tot & tp3[TAIL_ST][r]);
        end

        for (genvar s = 1; s < STAGES; s++) begin : g_unused_s
          assign p1[s] = '0;
          assign p2[s] = '0;
          assign p3[s] = '0;
        end

        assign pfull_hi[b] = p4_fin[NP-1:K-1];

        for (genvar r = 0; r < NREQ; r++) begin : g_pick4p
          if (r == 0) begin : g_r0
            assign grant_oh[0][0] = is_unique[0];
            assign grant_oh[1][0] = 1'b0;
            assign grant_oh[2][0] = 1'b0;
            assign grant_oh[3][0] = 1'b0;
          end else begin : g_rn
            assign grant_oh[0][r] = is_unique[r] & ~p1[STAGES][r - 1];
            assign grant_oh[1][r] = is_unique[r] &  p1[STAGES][r - 1] & ~p2[STAGES][r - 1];
            assign grant_oh[2][r] = is_unique[r] &  p2[STAGES][r - 1] & ~p3[STAGES][r - 1];
            assign grant_oh[3][r] = is_unique[r] &  p3[STAGES][r - 1] & ~p4_fin[r - 1];
          end
        end
      end else if ((K == 4) && (PAIR_N >= 4) && (PAIR_N < NP)) begin : g_k4_split
        // W8-D 3-way arrival-aware thermometer prefix tree:
        //   1) c03 (r=0..3, late Port 4/5 pair0/1_row_eq): c01_p1/c23_p1 = b_req[0]|b_req[1] (pure FF!),
        //      c01_p2 = b_req[0]&b_req[1]&~pair0_row_eq -> c03 is ONLY 1 stage after 6b row compare!
        //   2) m_alu (r=4..PAIR_N-1, 8 pure-FF ALU reqs): 3-stage Sklansky prefix in parallel with c03.
        //   3) m_tail (r=PAIR_N..NP-1, 6 AGU/STD reqs): 3-stage Sklansky prefix in parallel.
        //   4) Combine: p[4..PAIR_N-1] = c03 (+) m_alu (2 stages from pair0/1_row_eq),
        //               p[PAIR_N..NP-1] = a_tot (+) m_tail (3 stages from pair0/1_row_eq vs 5 before!).
        localparam int MID_NP  = PAIR_N - 4;
        localparam int MID_ST  = (MID_NP > 1) ? $clog2(MID_NP) : 0;
        localparam int TAIL_NP = NP - PAIR_N;
        localparam int TAIL_ST = (TAIL_NP > 1) ? $clog2(TAIL_NP) : 0;

        logic               c01_p1, c01_p2, c23_p1, c23_p2;
        logic               c03_p1, c03_p2, c03_p3, c03_p4;
        logic [MID_NP-1:0]  mp1 [MID_ST + 1], mp2 [MID_ST + 1], mp3 [MID_ST + 1], mp4 [MID_ST + 1];
        logic [TAIL_NP-1:0] tp1 [TAIL_ST + 1], tp2 [TAIL_ST + 1], tp3 [TAIL_ST + 1], tp4 [TAIL_ST + 1];
        logic [NP-1:0]      p4_fin;
        logic               a1_tot, a2_tot, a3_tot, a4_tot;

        // Head r=0..3: exact 6b row-only pair identities (c01_p1/c23_p1/c03_p1 have zero pair_eq dependency!)
        assign c01_p1 = b_req[0] | b_req[1];
        assign c01_p2 = b_req[0] & b_req[1] & ~pair0_row_eq;
        assign c23_p1 = b_req[2] | b_req[3];
        assign c23_p2 = b_req[2] & b_req[3] & ~pair1_row_eq;

        assign c03_p1 = c01_p1 | c23_p1;
        assign c03_p2 = c01_p2 | c23_p2 | (c01_p1 & c23_p1);
        assign c03_p3 = (c01_p2 & c23_p1) | (c01_p1 & c23_p2);
        assign c03_p4 = c01_p2 & c23_p2;

        assign p1[STAGES][0] = b_req[0];
        assign p2[STAGES][0] = 1'b0;
        assign p3[STAGES][0] = 1'b0;
        assign p4_fin[0]     = 1'b0;

        assign p1[STAGES][1] = c01_p1;
        assign p2[STAGES][1] = c01_p2;
        assign p3[STAGES][1] = 1'b0;
        assign p4_fin[1]     = 1'b0;

        assign p1[STAGES][2] = c01_p1 | b_req[2];
        assign p2[STAGES][2] = c01_p2 | (c01_p1 & b_req[2]);
        assign p3[STAGES][2] = c01_p2 & b_req[2];
        assign p4_fin[2]     = 1'b0;

        assign p1[STAGES][3] = c03_p1;
        assign p2[STAGES][3] = c03_p2;
        assign p3[STAGES][3] = c03_p3;
        assign p4_fin[3]     = c03_p4;

        // Mid r=4..PAIR_N-1 (pure FF pre-registered pairs: 3-stage Sklansky prefix)
        assign mp1[0] = is_unique[PAIR_N-1:4];
        assign mp2[0] = '0;
        assign mp3[0] = '0;
        assign mp4[0] = '0;
        for (genvar s = 0; s < MID_ST; s++) begin : g_mid_s
          localparam int HALF = 1 << s;
          for (genvar r = 0; r < MID_NP; r++) begin : g_mid_e
            if ((r & HALF) != 0) begin : g_comb
              localparam int L = (r & ~(HALF - 1)) - 1;
              assign mp1[s + 1][r] = mp1[s][L] | mp1[s][r];
              assign mp2[s + 1][r] = mp2[s][L] | mp2[s][r] | (mp1[s][L] & mp1[s][r]);
              assign mp3[s + 1][r] = mp3[s][L] | mp3[s][r] | (mp2[s][L] & mp1[s][r]) | (mp1[s][L] & mp2[s][r]);
              assign mp4[s + 1][r] = mp4[s][L] | mp4[s][r]
                                   | (mp3[s][L] & mp1[s][r])
                                   | (mp2[s][L] & mp2[s][r])
                                   | (mp1[s][L] & mp3[s][r]);
            end else begin : g_pass
              assign mp1[s + 1][r] = mp1[s][r];
              assign mp2[s + 1][r] = mp2[s][r];
              assign mp3[s + 1][r] = mp3[s][r];
              assign mp4[s + 1][r] = mp4[s][r];
            end
          end
        end

        for (genvar r = 0; r < MID_NP; r++) begin : g_out_m
          assign p1[STAGES][4 + r] = c03_p1 | mp1[MID_ST][r];
          assign p2[STAGES][4 + r] = c03_p2 | mp2[MID_ST][r] | (c03_p1 & mp1[MID_ST][r]);
          assign p3[STAGES][4 + r] = c03_p3 | mp3[MID_ST][r]
                                   | (c03_p2 & mp1[MID_ST][r]) | (c03_p1 & mp2[MID_ST][r]);
          assign p4_fin[4 + r]     = c03_p4 | mp4[MID_ST][r]
                                   | (c03_p3 & mp1[MID_ST][r])
                                   | (c03_p2 & mp2[MID_ST][r])
                                   | (c03_p1 & mp3[MID_ST][r]);
        end

        assign a1_tot = p1[STAGES][PAIR_N - 1];
        assign a2_tot = p2[STAGES][PAIR_N - 1];
        assign a3_tot = p3[STAGES][PAIR_N - 1];
        assign a4_tot = p4_fin[PAIR_N - 1];

        // Tail r=PAIR_N..NP-1 (AGU/STD: 3-stage Sklansky prefix + single combine with a_tot)
        assign tp1[0] = is_unique[NP-1:PAIR_N];
        assign tp2[0] = '0;
        assign tp3[0] = '0;
        assign tp4[0] = '0;
        for (genvar s = 0; s < TAIL_ST; s++) begin : g_tail_s
          localparam int HALF = 1 << s;
          for (genvar r = 0; r < TAIL_NP; r++) begin : g_tail_e
            if ((r & HALF) != 0) begin : g_comb
              localparam int L = (r & ~(HALF - 1)) - 1;
              assign tp1[s + 1][r] = tp1[s][L] | tp1[s][r];
              assign tp2[s + 1][r] = tp2[s][L] | tp2[s][r] | (tp1[s][L] & tp1[s][r]);
              assign tp3[s + 1][r] = tp3[s][L] | tp3[s][r] | (tp2[s][L] & tp1[s][r]) | (tp1[s][L] & tp2[s][r]);
              assign tp4[s + 1][r] = tp4[s][L] | tp4[s][r]
                                   | (tp3[s][L] & tp1[s][r])
                                   | (tp2[s][L] & tp2[s][r])
                                   | (tp1[s][L] & tp3[s][r]);
            end else begin : g_pass
              assign tp1[s + 1][r] = tp1[s][r];
              assign tp2[s + 1][r] = tp2[s][r];
              assign tp3[s + 1][r] = tp3[s][r];
              assign tp4[s + 1][r] = tp4[s][r];
            end
          end
        end

        for (genvar r = 0; r < TAIL_NP; r++) begin : g_out_t
          assign p1[STAGES][PAIR_N + r] = a1_tot | tp1[TAIL_ST][r];
          assign p2[STAGES][PAIR_N + r] = a2_tot | tp2[TAIL_ST][r] | (a1_tot & tp1[TAIL_ST][r]);
          assign p3[STAGES][PAIR_N + r] = a3_tot | tp3[TAIL_ST][r]
                                        | (a2_tot & tp1[TAIL_ST][r]) | (a1_tot & tp2[TAIL_ST][r]);
          assign p4_fin[PAIR_N + r]     = a4_tot | tp4[TAIL_ST][r]
                                        | (a3_tot & tp1[TAIL_ST][r])
                                        | (a2_tot & tp2[TAIL_ST][r])
                                        | (a1_tot & tp3[TAIL_ST][r]);
        end

        // Unused flat stages 1..STAGES-1 when split path is active
        for (genvar s = 1; s < STAGES; s++) begin : g_unused_s
          assign p1[s] = '0;
          assign p2[s] = '0;
          assign p3[s] = '0;
        end

        assign pfull_hi[b] = p4_fin[NP-1:K-1];

        for (genvar r = 0; r < NREQ; r++) begin : g_pick4s
          if (r == 0) begin : g_r0
            assign grant_oh[0][0] = is_unique[0];
            assign grant_oh[1][0] = 1'b0;
            assign grant_oh[2][0] = 1'b0;
            assign grant_oh[3][0] = 1'b0;
          end else begin : g_rn
            assign grant_oh[0][r] = is_unique[r] & ~p1[STAGES][r - 1];
            assign grant_oh[1][r] = is_unique[r] &  p1[STAGES][r - 1] & ~p2[STAGES][r - 1];
            assign grant_oh[2][r] = is_unique[r] &  p2[STAGES][r - 1] & ~p3[STAGES][r - 1];
            assign grant_oh[3][r] = is_unique[r] &  p3[STAGES][r - 1] & ~p4_fin[r - 1];
          end
        end
      end else begin : g_flat_pfx
        for (genvar s = 0; s < STAGES; s++) begin : g_stage
          localparam int HALF = 1 << s;
          for (genvar r = 0; r < NP; r++) begin : g_elem
            if ((r & HALF) != 0) begin : g_comb
              localparam int L = (r & ~(HALF - 1)) - 1;
              assign p1[s + 1][r] = p1[s][L] | p1[s][r];
              assign p2[s + 1][r] = p2[s][L] | p2[s][r] | (p1[s][L] & p1[s][r]);
              assign p3[s + 1][r] = p3[s][L] | p3[s][r] | (p2[s][L] & p1[s][r]) | (p1[s][L] & p2[s][r]);
            end else begin : g_pass
              assign p1[s + 1][r] = p1[s][r];
              assign p2[s + 1][r] = p2[s][r];
              assign p3[s + 1][r] = p3[s][r];
            end
          end
        end

        if (K == 4) begin : g_k4
          logic [NP-1:0] p4 [STAGES + 1];
          assign p4[0] = '0;
          for (genvar s = 0; s < STAGES; s++) begin : g_stage4
            localparam int HALF = 1 << s;
            for (genvar r = 0; r < NP; r++) begin : g_elem4
              if ((r & HALF) != 0) begin : g_comb4
                localparam int L = (r & ~(HALF - 1)) - 1;
                assign p4[s + 1][r] = p4[s][L] | p4[s][r]
                                    | (p3[s][L] & p1[s][r])
                                    | (p2[s][L] & p2[s][r])
                                    | (p1[s][L] & p3[s][r]);
              end else begin : g_pass4
                assign p4[s + 1][r] = p4[s][r];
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
        end else begin : g_k3
          assign pfull_hi[b] = p3[STAGES][NP-1:K-1];

          for (genvar r = 0; r < NREQ; r++) begin : g_pick3
            if (r == 0) begin : g_r0
              assign grant_oh[0][0] = is_unique[0];
              assign grant_oh[1][0] = 1'b0;
              assign grant_oh[2][0] = 1'b0;
            end else begin : g_rn
              assign grant_oh[0][r] = is_unique[r] & ~p1[STAGES][r - 1];
              assign grant_oh[1][r] = is_unique[r] &  p1[STAGES][r - 1] & ~p2[STAGES][r - 1];
              assign grant_oh[2][r] = is_unique[r] &  p2[STAGES][r - 1] & ~p3[STAGES][r - 1];
            end
          end
        end
      end

      for (genvar k = 0; k < K; k++) begin : g_addr
        logic [ROW_2D_W-1:0] rd_2d_oh;
        if (NREQ == 19) begin : g_addr19
          // Arrival-aware 2-level inverting root for late r=16..18 (AGU4/STD0/1):
          //   r=0..15 fold via AOI22 -> NAND4 -> NOR2 into fanout-1 dont_touch early_n (3 lv),
          //   late r=16..18 enter via AOI22/NAND2 -> root NAND3 (2 lv total from grant_oh[16..18]!).
          (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
          logic [ROW_2D_W-1:0] p_n [8];
          logic [ROW_2D_W-1:0] q0, q1, p16_17_n, p18_n;
          for (genvar j = 0; j < 8; j++) begin : g_p
            assign p_n[j] = ~((row_2d_oh[2*j]     & {ROW_2D_W{grant_oh[k][2*j]}}) |
                              (row_2d_oh[2*j + 1] & {ROW_2D_W{grant_oh[k][2*j + 1]}}));
          end
          assign q0       = ~(p_n[0] & p_n[1] & p_n[2] & p_n[3]);
          assign q1       = ~(p_n[4] & p_n[5] & p_n[6] & p_n[7]);
          assign early_n  = ~(q0 | q1);
          assign p16_17_n = ~((row_2d_oh[16] & {ROW_2D_W{grant_oh[k][16]}}) |
                              (row_2d_oh[17] & {ROW_2D_W{grant_oh[k][17]}}));
          assign p18_n    = ~(row_2d_oh[18] & {ROW_2D_W{grant_oh[k][18]}});
          assign rd_2d_oh = ~(early_n & p16_17_n & p18_n);
        end else begin : g_addr_gen
          ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
            .sel  (grant_oh[k]),
            .data (row_2d_oh),
            .out  (rd_2d_oh)
          );
        end
        assign bank_rd_lo[(b * K + k) * ROW_LO_N +: ROW_LO_N] = rd_2d_oh[ROW_LO_N-1:0];
        assign bank_rd_hi[(b * K + k) * ROW_HI_N +: ROW_HI_N] = rd_2d_oh[ROW_LO_N +: ROW_HI_N];
        assign bank_rd_grant[(b * K + k) * NREQ +: NREQ]      = grant_oh[k];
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
      logic [NREQ-1:0] b_req, is_unique;
      logic [NREQ-1:0] grant_oh [K];
      /* verilator lint_off UNUSEDSIGNAL */   // waiver: per-bank grant count flags not needed externally
      logic [K-1:0]    grant_v;
      /* verilator lint_on UNUSEDSIGNAL */

      for (genvar r = 0; r < NREQ; r++) begin : g_breq
        if (PRE_DEC) begin : g_breq_pre
          assign b_req[r] = req_valid[r] & req_bank_oh[r][b];
        end else begin : g_breq_dec
          assign b_req[r] = req_valid[r] && (req_preg[r][BANK_W-1:0] == BANK_W'(b));
        end
        assign is_unique[r] = b_req[r] && no_dup[r];
      end

      ttg_pick_k #(.N(NREQ), .K(K)) u_pick (
        .req     (is_unique),
        .pick_oh (grant_oh),
        .valid   (grant_v)
      );

      for (genvar k = 0; k < K; k++) begin : g_addr
        logic [ROW_2D_W-1:0] rd_2d_oh;
        if (NREQ == 19) begin : g_addr19
          // Arrival-aware 2-level inverting root for late r=16..18 (AGU4/STD0/1):
          //   r=0..15 fold via AOI22 -> NAND4 -> NOR2 into fanout-1 dont_touch early_n (3 lv),
          //   late r=16..18 enter via AOI22/NAND2 -> root NAND3 (2 lv total from grant_oh[16..18]!).
          (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
          logic [ROW_2D_W-1:0] p_n [8];
          logic [ROW_2D_W-1:0] q0, q1, p16_17_n, p18_n;
          for (genvar j = 0; j < 8; j++) begin : g_p
            assign p_n[j] = ~((row_2d_oh[2*j]     & {ROW_2D_W{grant_oh[k][2*j]}}) |
                              (row_2d_oh[2*j + 1] & {ROW_2D_W{grant_oh[k][2*j + 1]}}));
          end
          assign q0       = ~(p_n[0] & p_n[1] & p_n[2] & p_n[3]);
          assign q1       = ~(p_n[4] & p_n[5] & p_n[6] & p_n[7]);
          assign early_n  = ~(q0 | q1);
          assign p16_17_n = ~((row_2d_oh[16] & {ROW_2D_W{grant_oh[k][16]}}) |
                              (row_2d_oh[17] & {ROW_2D_W{grant_oh[k][17]}}));
          assign p18_n    = ~(row_2d_oh[18] & {ROW_2D_W{grant_oh[k][18]}});
          assign rd_2d_oh = ~(early_n & p16_17_n & p18_n);
        end else begin : g_addr_gen
          ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
            .sel  (grant_oh[k]),
            .data (row_2d_oh),
            .out  (rd_2d_oh)
          );
        end
        assign bank_rd_lo[(b * K + k) * ROW_LO_N +: ROW_LO_N] = rd_2d_oh[ROW_LO_N-1:0];
        assign bank_rd_hi[(b * K + k) * ROW_HI_N +: ROW_HI_N] = rd_2d_oh[ROW_LO_N +: ROW_HI_N];
        assign bank_rd_grant[(b * K + k) * NREQ +: NREQ]      = grant_oh[k];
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
