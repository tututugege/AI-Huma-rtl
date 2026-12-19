// Ref: back-end/Exu/Exu.cpp  Exu::ready (RR-stage 4-Bank x 3R/bank INT PRF bank arbiter)
`default_nettype none

// Pure combinational same-uop dedup + per-bank top-K arbiter for banked INT PRF.
// Requestors 0..NREQ-1 are ordered in fixed static priority (lowest index = highest priority), where
// 0..PAIR_N-1 are dual-source ALU/BRU pairs (2*k = src1, 2*k+1 = src2). Only same-uop src1 == src2
// deduplication is performed (eliminating the 19x18 cross-uop CAM); each bank b in 0..NBANK-1
// independently selects up to K rows using thermometer Sklansky prefix tree (K==3) or ttg_pick_k
// and muxes t=0 pre-decoded 2D one-hot row selects {hi_oh, lo_oh} for two-stage banked RF read.
module prf_bank_arb import ttg_cfg_pkg::*; #(
  parameter int NREQ     = 19,
  parameter int NBANK    = PRF_BANK_NUM,
  parameter int K        = PRF_BANK_RD_PORTS,
  parameter int PAIR_N   = 2 * ALU_NUM,
  parameter int INT_W    = $clog2(PRF_NUM),
  parameter int BANK_W   = $clog2(NBANK),
  parameter int ROW_W    = INT_W - BANK_W,
  parameter int ROW_LO_W = ROW_W / 2,
  parameter int ROW_HI_W = ROW_W - ROW_LO_W,
  parameter int ROW_LO_N = 1 << ROW_LO_W,
  parameter int ROW_HI_N = 1 << ROW_HI_W
) (
  input  logic [NREQ-1:0]             req_valid,
  input  logic [INT_W-1:0]            req_preg   [NREQ],
  output logic [NBANK*K*ROW_LO_N-1:0] bank_rd_lo,
  output logic [NBANK*K*ROW_HI_N-1:0] bank_rd_hi,
  output logic [NBANK*K-1:0]          rd_sel     [NREQ],
  output logic [NREQ-1:0]             req_ok
);

  localparam int ROW_2D_W = ROW_HI_N + ROW_LO_N;
  localparam int NPAIR    = (PAIR_N > 1) ? (PAIR_N / 2) : 1;

  // Parallel t=0 2D row pre-decode and same-uop src1 == src2 dedup (odd r < PAIR_N only)
  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];
  logic [NPAIR-1:0]    pair_dup;
  logic [NREQ-1:0]     no_dup;

  for (genvar r = 0; r < NREQ; r++) begin : g_pre
    logic [ROW_LO_W-1:0] r_lo;
    logic [ROW_HI_W-1:0] r_hi;
    assign r_lo = req_preg[r][BANK_W +: ROW_LO_W];
    assign r_hi = req_preg[r][BANK_W + ROW_LO_W +: ROW_HI_W];
    assign row_2d_oh[r] = {ROW_HI_N'(1) << r_hi, ROW_LO_N'(1) << r_lo};

    if ((r < PAIR_N) && ((r & 1) != 0)) begin : g_pair_dup
      assign pair_dup[r / 2] = req_valid[r - 1] && (req_preg[r - 1] == req_preg[r]);
      assign no_dup[r]       = !pair_dup[r / 2];
    end else begin : g_no_dup
      assign no_dup[r]       = 1'b1;
    end
  end
  if (PAIR_N < 2) begin : g_no_pairs
    assign pair_dup[0] = 1'b0;
  end

  logic [K-1:0] b_sel [NBANK * NREQ];

  // For K == 3, use a monotonic thermometer Sklansky prefix tree (zero XOR/XNOR gates) and drive req_ok directly
  // from bank full flag + same-uop pair grant (bypassing the 4x3 b_sel + 12-way OR reduction).
  if (K == 3 && NREQ > 1) begin : g_k3
    localparam int NP     = NREQ - 1;   // exclusive prefix counts only read indices 0 .. NREQ-2
    localparam int STAGES = (NP > 1) ? $clog2(NP) : 0;

    logic [NREQ-1:0] b_req_arr  [NBANK];
    logic [NP-1:0]   p3_fin_arr [NBANK];
    logic [NREQ-1:0] grant_any_b [NBANK];

    for (genvar b = 0; b < NBANK; b++) begin : g_bank
      logic [NREQ-1:0] b_req, is_unique;
      logic [NP-1:0]   p1 [STAGES + 1];
      logic [NP-1:0]   p2 [STAGES + 1];
      logic [NP-1:0]   p3 [STAGES + 1];
      logic [NREQ-1:0] grant_oh [K];

      for (genvar r = 0; r < NREQ; r++) begin : g_breq
        assign b_req[r]     = req_valid[r] && (req_preg[r][BANK_W-1:0] == BANK_W'(b));
        assign is_unique[r] = b_req[r] && no_dup[r];
      end
      assign b_req_arr[b] = b_req;

      assign p1[0] = is_unique[NP-1:0];
      assign p2[0] = '0;
      assign p3[0] = '0;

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

      assign p3_fin_arr[b] = p3[STAGES];

      for (genvar r = 0; r < NREQ; r++) begin : g_pick
        if (r == 0) begin : g_r0
          assign grant_oh[0][0]    = is_unique[0];
          assign grant_oh[1][0]    = 1'b0;
          assign grant_oh[2][0]    = 1'b0;
          assign grant_any_b[b][0] = 1'b0;
        end else begin : g_rn
          assign grant_oh[0][r] = is_unique[r] & ~p1[STAGES][r - 1];
          assign grant_oh[1][r] = is_unique[r] &  p1[STAGES][r - 1] & ~p2[STAGES][r - 1];
          assign grant_oh[2][r] = is_unique[r] &  p2[STAGES][r - 1] & ~p3[STAGES][r - 1];
          if ((r + 1 < PAIR_N) && ((r & 1) == 0) && (r + 1 >= 3)) begin : g_ga
            assign grant_any_b[b][r] = (r < 3) ? is_unique[r] : (is_unique[r] & ~p3[STAGES][r - 1]);
          end else begin : g_noga
            assign grant_any_b[b][r] = 1'b0;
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
        for (genvar k = 0; k < K; k++) begin : g_k
          if ((r < PAIR_N) && ((r & 1) != 0)) begin : g_pair_sel
            assign b_sel[b * NREQ + r][k] = grant_oh[k][r] || (b_req[r] && pair_dup[r / 2] && grant_oh[k][r - 1]);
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
      if (r < 3) begin : g_ok_lo
        assign req_ok[r] = 1'b1;
      end else begin : g_ok_hi
        logic bank_not_full;
        always_comb begin
          bank_not_full = 1'b0;
          for (int b = 0; b < NBANK; b++)
            bank_not_full = bank_not_full | (b_req_arr[b][r] && !p3_fin_arr[b][r - 1]);
        end
        if ((r < PAIR_N) && ((r & 1) != 0)) begin : g_ok_pair
          logic prev_granted;
          always_comb begin
            prev_granted = 1'b0;
            for (int b = 0; b < NBANK; b++) prev_granted = prev_granted | grant_any_b[b][r - 1];
          end
          assign req_ok[r] = !req_valid[r] || bank_not_full || (pair_dup[r / 2] && prev_granted);
        end else begin : g_ok_nopair
          assign req_ok[r] = !req_valid[r] || bank_not_full;
        end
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
        assign b_req[r]     = req_valid[r] && (req_preg[r][BANK_W-1:0] == BANK_W'(b));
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
        for (genvar k = 0; k < K; k++) begin : g_k
          if ((r < PAIR_N) && ((r & 1) != 0)) begin : g_pair_sel
            assign b_sel[b * NREQ + r][k] = grant_oh[k][r] || (b_req[r] && pair_dup[r / 2] && grant_oh[k][r - 1]);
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
