// Ref: back-end/Exu/Exu.cpp  Exu::ready (RR-stage 4-Bank x 3R/bank INT PRF bank arbiter)
`default_nettype none

// Pure combinational parallel global dedup + per-bank top-K arbiter for banked INT PRF.
// Requestors 0..NREQ-1 are ordered in fixed static priority (lowest index = highest priority).
// Global dedup computes pairwise preg equality once outside the bank loop; each bank b in 0..NBANK-1
// independently selects up to K unique rows using thermometer Kogge-Stone ttg_pick_k and muxes
// t=0 pre-decoded 2D one-hot row selects {hi_oh, lo_oh} for two-stage banked RF read.
module prf_bank_arb import ttg_cfg_pkg::*; #(
  parameter int NREQ     = 19,
  parameter int NBANK    = PRF_BANK_NUM,
  parameter int K        = PRF_BANK_RD_PORTS,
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

  // Parallel t=0 2D row pre-decode and global pairwise dedup (shared across all NBANK banks)
  logic [ROW_2D_W-1:0] row_2d_oh [NREQ];
  logic [NREQ-1:0]     dup_cand  [NREQ];
  logic [NREQ-1:0]     no_dup;

  for (genvar r = 0; r < NREQ; r++) begin : g_pre
    logic [ROW_LO_W-1:0] r_lo;
    logic [ROW_HI_W-1:0] r_hi;
    assign r_lo = req_preg[r][BANK_W +: ROW_LO_W];
    assign r_hi = req_preg[r][BANK_W + ROW_LO_W +: ROW_HI_W];
    assign row_2d_oh[r] = {ROW_HI_N'(1) << r_hi, ROW_LO_N'(1) << r_lo};

    for (genvar j = 0; j < NREQ; j++) begin : g_j
      if (j < r) begin : g_lt
        assign dup_cand[r][j] = req_valid[j] && (req_preg[j] == req_preg[r]);
      end else begin : g_ge
        assign dup_cand[r][j] = 1'b0;
      end
    end
    assign no_dup[r] = !(|dup_cand[r]);
  end

  logic [K-1:0] b_sel [NBANK * NREQ];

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
        assign b_sel[b * NREQ + r][k] = grant_oh[k][r] || (b_req[r] && (|(dup_cand[r] & grant_oh[k])));
      end
    end
  end

  for (genvar r = 0; r < NREQ; r++) begin : g_out
    for (genvar b = 0; b < NBANK; b++) begin : g_ob
      assign rd_sel[r][b*K +: K] = b_sel[b * NREQ + r];
    end
    assign req_ok[r] = !req_valid[r] || (|rd_sel[r]);
  end

endmodule

`default_nettype wire
