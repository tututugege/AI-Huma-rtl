// Ref: back-end/Exu/Exu.cpp  Exu::ready (RR-stage 4-Bank x 4R/bank INT PRF bank arbiter, Wave 4E Rec-F)
`default_nettype none

// Pure combinational partitioned low-depth dedup + per-bank top-K arbiter for banked INT PRF.
// Requestors 0..NREQ-1 are ordered in fixed static priority (lowest index = highest priority):
//   - 0 .. PAIR_N-1           : dual-source ALU/BRU pairs {2*k, 2*k+1} (same-uop src1==src2 only, 0 cross-uop CAM)
//   - PAIR_N .. PAIR_N+AGU_N-1: intra-AGU dedup group (collapses sp/base bursts; max 4-way OR for AGU_N=5)
//   - PAIR_N+AGU_N .. NREQ-1  : intra-STD dedup group (1 comparator for STD_N=2)
// Each bank b in 0..NBANK-1 independently selects up to K unique rows using a zero-XOR monotonic thermometer
// Sklansky prefix tree (K==3 or K==4) or ttg_pick_k, muxing t=0 pre-decoded 2D one-hot row selects {hi_oh, lo_oh}.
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
  parameter logic [N_PAIRS-1:0] PRE_PAIR_MASK = {N_PAIRS{1'b1}}
) (
  input  logic [NREQ-1:0]             req_valid,
  input  logic [INT_W-1:0]            req_preg   [NREQ],
  /* verilator lint_off UNUSEDSIGNAL */   // waiver: used only when PRE_DEC == 1
  input  logic [NREQ-1:0][NBANK-1:0]  req_bank_oh,
  input  logic [N_PAIRS-1:0]          pair_eq,
  /* verilator lint_on UNUSEDSIGNAL */
  output logic [NBANK*K*ROW_LO_N-1:0] bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0] bank_rd_hi,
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
  logic [NREQ-1:0]     no_dup;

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
        assign is_unique[r] = b_req[r] && no_dup[r];
      end
      assign b_req_hi[b] = b_req[NREQ-1:K];

      assign p1[0] = is_unique[NP-1:0];
      assign p2[0] = '0;
      assign p3[0] = '0;

      if ((K == 4) && (PAIR_N > 0) && (PAIR_N < NP)) begin : g_k4_split
        // Compute ALU PAIR_N prefix (pair-only dedup, 1 comp max) in parallel with AGU/STD tail prefix
        // (4-way dedup OR), then merge ALU total into r >= PAIR_N in a single associative combine stage.
        localparam int ALU_NP  = PAIR_N;
        localparam int ALU_ST  = (ALU_NP > 1) ? $clog2(ALU_NP) : 0;
        localparam int TAIL_NP = NP - PAIR_N;
        localparam int TAIL_ST = (TAIL_NP > 1) ? $clog2(TAIL_NP) : 0;

        logic [ALU_NP-1:0]  ap1 [ALU_ST + 1], ap2 [ALU_ST + 1], ap3 [ALU_ST + 1], ap4 [ALU_ST + 1];
        logic [TAIL_NP-1:0] tp1 [TAIL_ST + 1], tp2 [TAIL_ST + 1], tp3 [TAIL_ST + 1], tp4 [TAIL_ST + 1];
        logic [NP-1:0]      p4_fin;
        logic               a1_tot, a2_tot, a3_tot, a4_tot;

        assign ap1[0] = is_unique[ALU_NP-1:0];
        assign ap2[0] = '0;
        assign ap3[0] = '0;
        assign ap4[0] = '0;
        for (genvar s = 0; s < ALU_ST; s++) begin : g_alu_s
          localparam int HALF = 1 << s;
          for (genvar r = 0; r < ALU_NP; r++) begin : g_alu_e
            if ((r & HALF) != 0) begin : g_comb
              localparam int L = (r & ~(HALF - 1)) - 1;
              assign ap1[s + 1][r] = ap1[s][L] | ap1[s][r];
              assign ap2[s + 1][r] = ap2[s][L] | ap2[s][r] | (ap1[s][L] & ap1[s][r]);
              assign ap3[s + 1][r] = ap3[s][L] | ap3[s][r] | (ap2[s][L] & ap1[s][r]) | (ap1[s][L] & ap2[s][r]);
              assign ap4[s + 1][r] = ap4[s][L] | ap4[s][r]
                                   | (ap3[s][L] & ap1[s][r])
                                   | (ap2[s][L] & ap2[s][r])
                                   | (ap1[s][L] & ap3[s][r]);
            end else begin : g_pass
              assign ap1[s + 1][r] = ap1[s][r];
              assign ap2[s + 1][r] = ap2[s][r];
              assign ap3[s + 1][r] = ap3[s][r];
              assign ap4[s + 1][r] = ap4[s][r];
            end
          end
        end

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

        assign a1_tot = ap1[ALU_ST][ALU_NP-1];
        assign a2_tot = ap2[ALU_ST][ALU_NP-1];
        assign a3_tot = ap3[ALU_ST][ALU_NP-1];
        assign a4_tot = ap4[ALU_ST][ALU_NP-1];

        for (genvar r = 0; r < ALU_NP; r++) begin : g_out_a
          assign p1[STAGES][r] = ap1[ALU_ST][r];
          assign p2[STAGES][r] = ap2[ALU_ST][r];
          assign p3[STAGES][r] = ap3[ALU_ST][r];
          assign p4_fin[r]     = ap4[ALU_ST][r];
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
        ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
          .sel  (grant_oh[k]),
          .data (row_2d_oh),
          .out  (rd_2d_oh)
        );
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
        ttg_onehot_mux #(.N(NREQ), .W(ROW_2D_W)) u_addr (
          .sel  (grant_oh[k]),
          .data (row_2d_oh),
          .out  (rd_2d_oh)
        );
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
