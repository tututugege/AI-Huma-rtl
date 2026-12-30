// Ref: back-end/Exu/Exu.cpp  Exu::ready (RR-stage 4-Bank x 4R/bank INT PRF bank arbiter)
`default_nettype none

// Pure combinational partitioned low-depth dedup + per-bank top-4 arbiter for banked INT PRF (19R -> 4B x 4R).
// Wave 12 P1-6: single production path (all pre-decoded qualifiers launch at t=0 from pure FFs in iss_rr_reg:
//   - req_bank_oh, pair_eq[5:0], pre_agu_dup_cmp[9:0], pre_std_dup_cmp, pre_int_b_uniq, pre_int_pr_p1/p2;
//   - dead PRE_*=0 / g_gen / g_k4_split / g_flat_pfx / g_k3 arms and dead bank_rd_grant bus removed).
// Requestors 0..18 in fixed static priority (lowest index = highest priority):
//   - 0..11  : 6 dual-source ALU/BRU pairs {2*k, 2*k+1} (Port 4, Port 5, Port 0..3; same-uop src1==src2 dedup)
//   - 12..16 : 5 AGU ports (Port 6..10 src1; intra-AGU dedup via pre_agu_dup_cmp[9:0])
//   - 17..18 : 2 STD ports (Port 11..12 src2; intra-STD dedup via pre_std_dup_cmp)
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
  parameter int N_PAIRS  = PAIR_N / 2,
  parameter int N_AGU_EQ = AGU_N * (AGU_N - 1) / 2
) (
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: req_preg[BANK_W-1:0] pre-decoded; req_valid[0..3] selective
  input  logic [NREQ-1:0]                     req_valid,
  input  logic [INT_W-1:0]                    req_preg        [NREQ],
  input  logic [NREQ-1:0][NBANK-1:0]          req_bank_oh,
  /* verilator lint_on UNUSEDSIGNAL */
  input  logic [N_PAIRS-1:0]                  pair_eq,
  input  logic [N_AGU_EQ-1:0]                 pre_agu_dup_cmp,
  input  logic                                pre_std_dup_cmp,
  input  logic [NBANK-1:0][NREQ-1:PAIR_N]     pre_int_b_uniq,
  input  logic [NBANK-1:0][N_PAIRS-1:0]       pre_int_pr_p1,
  input  logic [NBANK-1:0][N_PAIRS-1:0]       pre_int_pr_p2,
  output logic [NBANK*K*ROW_LO_N-1:0]         bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0]         bank_rd_hi,
  output logic [NBANK*K-1:0]                  rd_sel          [NREQ],
  output logic [NREQ-1:0]                     req_ok
);

  localparam int ROW_2D_W = ROW_HI_N + ROW_LO_N;
  localparam int AGU_BASE = PAIR_N;
  localparam int STD_BASE = PAIR_N + AGU_N;
  localparam int NP       = NREQ - 1;
  localparam int TAIL_NP  = NP - PAIR_N;

`ifndef SYNTHESIS
  if (NREQ != 19 || NBANK != 4 || K != 4 || PAIR_N != 12 || AGU_N != 5 || TAIL_NP != 6) begin : g_cfg_chk
    $error("prf_bank_arb: requires production 19R -> 4B x 4R config (PAIR_N=12, AGU_N=5)");
  end
`endif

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

  localparam int N_DUP_COMP = dup_offset(NREQ);  // 6 pair + 10 AGU + 1 STD = 17

  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];
  logic [N_DUP_COMP-1:0] dup_cmp;
  logic [NREQ-1:0]       no_dup;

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
      if (r < PAIR_N) begin : g_pair_pre
        assign dup_cmp[OFF] = req_valid[J0] & pair_eq[r / 2];
      end else if (r < STD_BASE) begin : g_agu_pre
        localparam int A       = r - AGU_BASE;
        localparam int AGU_OFF = A * (A - 1) / 2;
        assign dup_cmp[OFF +: NJ] = pre_agu_dup_cmp[AGU_OFF +: NJ];
      end else begin : g_std_pre
        assign dup_cmp[OFF] = pre_std_dup_cmp;
      end
      assign no_dup[r] = !(|dup_cmp[OFF +: NJ]);
    end else begin : g_nodup
      assign no_dup[r] = 1'b1;
    end
  end

  // lint sink: no_dup[PAIR_N..NREQ-1] bypassed by pure-FF pre_int_b_uniq
  logic unused_nodup_hi;
  assign unused_nodup_hi = ^no_dup[NREQ-1:PAIR_N];

  logic [K-1:0]    b_sel    [NBANK * NREQ];
  logic [NREQ-1:K] b_req_hi [NBANK];
  logic [NP-1:K-1] pfull_hi [NBANK];

  for (genvar b = 0; b < NBANK; b++) begin : g_bank
    logic [NREQ-1:0] b_req, is_unique;
    logic [NP-1:0]   p1_fin, p2_fin, p3_fin, p4_fin;
    logic [NREQ-1:0] grant_oh [K];

    for (genvar r = 0; r < NREQ; r++) begin : g_breq
      if ((r == AGU_BASE) || (r == STD_BASE)) begin : g_breq_uniq
        assign b_req[r] = pre_int_b_uniq[b][r];
      end else begin : g_breq_pre
        assign b_req[r] = req_valid[r] & req_bank_oh[r][b];
      end
    end

    for (genvar r = 0; r < NREQ; r++) begin : g_uniq
      if (r >= PAIR_N) begin : g_u_pre
        assign is_unique[r] = pre_int_b_uniq[b][r];
      end else begin : g_u_pair
        assign is_unique[r] = b_req[r] & no_dup[r];
      end
    end
    assign b_req_hi[b] = b_req[NREQ-1:K];

    // Balanced 4-stage pair-compressed monotonic thermometer prefix tree (zero XOR):
    //   Stage 0: pure-FF pr_p1/p2[0..5] and pre_int_b_uniq[12..17] at t=0.
    //   Stages 1..3: Q0..Q2 -> H02/H03/Q12 -> tot_0_11 & p[0..11], parallel with 3-pair tail tp[0..5].
    //   Stage 4: tot_0_11 (+) tp[0..5] -> p[12..17].
    logic [5:0] pr_p1, pr_p2;
    logic       q0_1, q0_2, q0_3, q0_4;
    logic       q1_1, q1_2, q1_3, q1_4;
    logic       q2_1, q2_2, q2_3, q2_4;
    logic       p410_1, p410_2, p410_3;
    logic       h02_1, h02_2, h02_3, h02_4;
    logic       h03_1, h03_2, h03_3, h03_4;
    logic       q12_1, q12_2, q12_3, q12_4;
    logic       a1_tot, a2_tot, a3_tot, a4_tot;
    logic [2:0] tq1, tq2;
    logic       t01_1, t01_2, t01_3, t01_4;
    logic [TAIL_NP-1:0] tp1, tp2, tp3, tp4;

    assign pr_p1 = pre_int_pr_p1[b];
    assign pr_p2 = pre_int_pr_p2[b];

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

    assign p1_fin[0] = b_req[0];
    assign p2_fin[0] = 1'b0;
    assign p3_fin[0] = 1'b0;
    assign p4_fin[0] = 1'b0;

    assign p1_fin[1] = pr_p1[0];
    assign p2_fin[1] = pr_p2[0];
    assign p3_fin[1] = 1'b0;
    assign p4_fin[1] = 1'b0;

    assign p1_fin[2] = pr_p1[0] | b_req[2];
    assign p2_fin[2] = pr_p2[0] | (pr_p1[0] & b_req[2]);
    assign p3_fin[2] = pr_p2[0] & b_req[2];
    assign p4_fin[2] = 1'b0;

    assign p1_fin[3] = q0_1;
    assign p2_fin[3] = q0_2;
    assign p3_fin[3] = q0_3;
    assign p4_fin[3] = q0_4;

    assign p1_fin[4] = q0_1 | b_req[4];
    assign p2_fin[4] = q0_2 | (q0_1 & b_req[4]);
    assign p3_fin[4] = q0_3 | (q0_2 & b_req[4]);
    assign p4_fin[4] = q0_4 | (q0_3 & b_req[4]);

    assign p1_fin[5] = h02_1;
    assign p2_fin[5] = h02_2;
    assign p3_fin[5] = h02_3;
    assign p4_fin[5] = h02_4;

    assign p1_fin[6] = h02_1 | b_req[6];
    assign p2_fin[6] = h02_2 | (h02_1 & b_req[6]);
    assign p3_fin[6] = h02_3 | (h02_2 & b_req[6]);
    assign p4_fin[6] = h02_4 | (h02_3 & b_req[6]);

    assign p1_fin[7] = h03_1;
    assign p2_fin[7] = h03_2;
    assign p3_fin[7] = h03_3;
    assign p4_fin[7] = h03_4;

    assign p1_fin[8] = h03_1 | b_req[8];
    assign p2_fin[8] = h03_2 | (h03_1 & b_req[8]);
    assign p3_fin[8] = h03_3 | (h03_2 & b_req[8]);
    assign p4_fin[8] = h03_4 | (h03_3 & b_req[8]);

    assign p1_fin[9] = h03_1 | pr_p1[4];
    assign p2_fin[9] = h03_2 | pr_p2[4] | (h03_1 & pr_p1[4]);
    assign p3_fin[9] = h03_3 | (h03_2 & pr_p1[4]) | (h03_1 & pr_p2[4]);
    assign p4_fin[9] = h03_4 | (h03_3 & pr_p1[4]) | (h03_2 & pr_p2[4]);

    assign p1_fin[10] = h03_1 | p410_1;
    assign p2_fin[10] = h03_2 | p410_2 | (h03_1 & p410_1);
    assign p3_fin[10] = h03_3 | p410_3 | (h03_2 & p410_1) | (h03_1 & p410_2);
    assign p4_fin[10] = h03_4 | (h03_3 & p410_1) | (h03_2 & p410_2) | (h03_1 & p410_3);

    assign p1_fin[11] = a1_tot;
    assign p2_fin[11] = a2_tot;
    assign p3_fin[11] = a3_tot;
    assign p4_fin[11] = a4_tot;

    // Parallel 3-pair tail tree for r=12..17 (AGU0..4 + STD0)
    for (genvar kp = 0; kp < 3; kp++) begin : g_tp
      assign tq1[kp] = is_unique[PAIR_N + 2*kp] | is_unique[PAIR_N + 2*kp + 1];
      assign tq2[kp] = is_unique[PAIR_N + 2*kp] & is_unique[PAIR_N + 2*kp + 1];
    end
    assign t01_1 = tq1[0] | tq1[1];
    assign t01_2 = tq2[0] | tq2[1] | (tq1[0] & tq1[1]);
    assign t01_3 = (tq2[0] & tq1[1]) | (tq1[0] & tq2[1]);
    assign t01_4 = tq2[0] & tq2[1];

    assign tp1[0] = is_unique[PAIR_N + 0];
    assign tp2[0] = 1'b0;
    assign tp3[0] = 1'b0;
    assign tp4[0] = 1'b0;

    assign tp1[1] = tq1[0];
    assign tp2[1] = tq2[0];
    assign tp3[1] = 1'b0;
    assign tp4[1] = 1'b0;

    assign tp1[2] = tq1[0] | is_unique[PAIR_N + 2];
    assign tp2[2] = tq2[0] | (tq1[0] & is_unique[PAIR_N + 2]);
    assign tp3[2] = tq2[0] & is_unique[PAIR_N + 2];
    assign tp4[2] = 1'b0;

    assign tp1[3] = t01_1;
    assign tp2[3] = t01_2;
    assign tp3[3] = t01_3;
    assign tp4[3] = t01_4;

    assign tp1[4] = t01_1 | is_unique[PAIR_N + 4];
    assign tp2[4] = t01_2 | (t01_1 & is_unique[PAIR_N + 4]);
    assign tp3[4] = t01_3 | (t01_2 & is_unique[PAIR_N + 4]);
    assign tp4[4] = t01_4 | (t01_3 & is_unique[PAIR_N + 4]);

    assign tp1[5] = t01_1 | tq1[2];
    assign tp2[5] = t01_2 | tq2[2] | (t01_1 & tq1[2]);
    assign tp3[5] = t01_3 | (t01_2 & tq1[2]) | (t01_1 & tq2[2]);
    assign tp4[5] = t01_4 | (t01_3 & tq1[2]) | (t01_2 & tq2[2]);

    for (genvar r = 0; r < TAIL_NP; r++) begin : g_out_t
      assign p1_fin[PAIR_N + r] = a1_tot | tp1[r];
      assign p2_fin[PAIR_N + r] = a2_tot | tp2[r] | (a1_tot & tp1[r]);
      assign p3_fin[PAIR_N + r] = a3_tot | tp3[r] | (a2_tot & tp1[r]) | (a1_tot & tp2[r]);
      assign p4_fin[PAIR_N + r] = a4_tot | tp4[r] | (a3_tot & tp1[r]) | (a2_tot & tp2[r]) | (a1_tot & tp3[r]);
    end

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

    // Arrival-aware 2-level inverting root for late r=16..18 (AGU4/STD0/1):
    //   r=0..15 fold via AOI22 -> NAND4 -> NOR2 into fanout-1 dont_touch early_n (3 lv),
    //   late r=16..18 enter via AOI22/NAND2 -> root NAND3 (2 lv total from grant_oh[16..18]).
    for (genvar k = 0; k < K; k++) begin : g_addr
      (* dont_touch = "true" *) logic [ROW_2D_W-1:0] early_n;
      logic [ROW_2D_W-1:0] p_n [8];
      logic [ROW_2D_W-1:0] q0, q1, p16_17_n, p18_n, rd_2d_oh;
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

endmodule

`default_nettype wire
