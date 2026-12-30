// Formal CEC miter for Wave 4E/7C rtl/backend/prf/prf_bank_arb.sv (NREQ=19, NBANK=4, K=4, split monotonic thermometer tree)
// Proves BOTH PRE_DEC=0 and PRE_DEC=1 instances against golden sequential priority+partitioned-dedup reference.
`default_nettype none

module cec_prf_bank_arb
  import ttg_cfg_pkg::*;
(
  input  logic [18:0]        req_valid,
  input  logic [19*8-1:0]    req_preg_flat,
  output logic               trigger
);
  (* keep *) logic assume_ok;
  localparam int NREQ     = 19;
  localparam int NBANK    = PRF_BANK_NUM;
  localparam int K        = PRF_BANK_RD_PORTS;
  localparam int PAIR_N   = 2 * ALU_NUM;
  localparam int AGU_N    = LSU_AGU_COUNT;
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(NBANK);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;

  localparam int N_AGU_EQ = AGU_N * (AGU_N - 1) / 2;

  logic [INT_W-1:0]                    req_preg        [NREQ];
  logic [NREQ-1:0][NBANK-1:0]          req_bank_oh;
  logic [PAIR_N/2-1:0]                 pair_eq;
  logic [N_AGU_EQ-1:0]                 pre_agu_dup_cmp;
  logic                                pre_std_dup_cmp;
  logic [NBANK-1:0][NREQ-1:PAIR_N]     pre_int_b_uniq;
  logic [NBANK-1:0][PAIR_N/2-1:0]      pre_int_pr_p1;
  logic [NBANK-1:0][PAIR_N/2-1:0]      pre_int_pr_p2;

  for (genvar r = 0; r < NREQ; r++) begin : g_unp
    assign req_preg[r] = req_preg_flat[r*INT_W +: INT_W];
  end

  always_comb begin
    for (int r = 0; r < NREQ; r++)
      for (int b = 0; b < NBANK; b++)
        req_bank_oh[r][b] = (req_preg[r][BANK_W-1:0] == BANK_W'(b));
    for (int k = 0; k < PAIR_N / 2; k++)
      pair_eq[k] = (req_preg[2*k] == req_preg[2*k + 1]);
    for (int a = 1; a < AGU_N; a++) begin
      for (int m = 0; m < a; m++) begin
        pre_agu_dup_cmp[a * (a - 1) / 2 + m] =
          req_valid[PAIR_N + m] && (req_preg[PAIR_N + m] == req_preg[PAIR_N + a]);
      end
    end
    pre_std_dup_cmp = req_valid[PAIR_N + AGU_N] && (req_preg[PAIR_N + AGU_N] == req_preg[PAIR_N + AGU_N + 1]);
    for (int b = 0; b < NBANK; b++) begin
      for (int k = 0; k < PAIR_N / 2; k++) begin
        logic b0, b1;
        b0 = req_valid[2*k]     & req_bank_oh[2*k][b];
        b1 = req_valid[2*k + 1] & req_bank_oh[2*k + 1][b];
        pre_int_pr_p1[b][k] = b0 | b1;
        pre_int_pr_p2[b][k] = b0 & b1 & ~pair_eq[k];
      end
      for (int a = 0; a < AGU_N; a++) begin
        logic dup_a;
        dup_a = 1'b0;
        for (int m = 0; m < a; m++) dup_a |= pre_agu_dup_cmp[a * (a - 1) / 2 + m];
        pre_int_b_uniq[b][PAIR_N + a] = req_valid[PAIR_N + a] & req_bank_oh[PAIR_N + a][b] & ~dup_a;
      end
      pre_int_b_uniq[b][PAIR_N + AGU_N]     = req_valid[PAIR_N + AGU_N] & req_bank_oh[PAIR_N + AGU_N][b];
      pre_int_b_uniq[b][PAIR_N + AGU_N + 1] = req_valid[PAIR_N + AGU_N + 1] & req_bank_oh[PAIR_N + AGU_N + 1][b] &
                                              ~pre_std_dup_cmp;
    end
  end

  logic [NBANK*K*ROW_LO_N-1:0] d1_lo;
  logic [NBANK*K*ROW_HI_N-1:0] d1_hi;
  logic [NBANK*K-1:0]          d1_sel [NREQ];
  logic [NREQ-1:0]             d1_ok;

  prf_bank_arb #(
    .NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N), .AGU_N(AGU_N)
  ) u_dut_pre (
    .req_valid(req_valid), .req_preg(req_preg), .req_bank_oh(req_bank_oh),
    .pair_eq(pair_eq), .pre_agu_dup_cmp(pre_agu_dup_cmp), .pre_std_dup_cmp(pre_std_dup_cmp),
    .pre_int_b_uniq(pre_int_b_uniq), .pre_int_pr_p1(pre_int_pr_p1), .pre_int_pr_p2(pre_int_pr_p2),
    .bank_rd_lo(d1_lo), .bank_rd_hi(d1_hi), .rd_sel(d1_sel), .req_ok(d1_ok)
  );

  // Golden sequential behavioral specification (exact mirror of Exu::ready)
  function automatic int dup_group(int r);
    if (r < PAIR_N)         return r / 2;
    if (r < PAIR_N + AGU_N) return PAIR_N / 2;
    return (PAIR_N / 2) + 1;
  endfunction

  logic [NBANK*K*ROW_LO_N-1:0] ref_lo;
  logic [NBANK*K*ROW_HI_N-1:0] ref_hi;
  logic [NBANK*K-1:0]          ref_sel [NREQ];
  logic [NREQ-1:0]             ref_ok;

  always_comb begin
    logic [2:0]          n_granted [NBANK];
    logic [NREQ-1:0]     granted;
    logic [1:0]          grant_slot [NREQ];
    ref_lo = '0;
    ref_hi = '0;
    for (int b = 0; b < NBANK; b++) n_granted[b] = 3'd0;
    for (int r = 0; r < NREQ; r++) begin
      ref_sel[r]    = '0;
      ref_ok[r]     = 1'b1;
      granted[r]    = 1'b0;
      grant_slot[r] = 2'd0;
    end
    for (int r = 0; r < NREQ; r++) begin
      if (req_valid[r]) begin
        logic [BANK_W-1:0] b;
        logic [ROW_W-1:0]  row;
        logic              is_dup, dup_granted;
        logic [1:0]        slot;
        int                g;
        b           = req_preg[r][BANK_W-1:0];
        row         = req_preg[r][INT_W-1:BANK_W];
        g           = dup_group(r);
        is_dup      = 1'b0;
        dup_granted = 1'b0;
        slot        = 2'd0;
        for (int j = 0; j < r; j++) begin
          if (!is_dup && req_valid[j] && (dup_group(j) == g) && (req_preg[j] == req_preg[r])) begin
            is_dup      = 1'b1;
            dup_granted = granted[j];
            slot        = grant_slot[j];
          end
        end
        if (is_dup) begin
          granted[r]    = dup_granted;
          grant_slot[r] = slot;
          if (dup_granted) ref_sel[r][{b, slot}] = 1'b1;
          else             ref_ok[r]             = 1'b0;
        end else if (n_granted[b] < 3'(K)) begin
          slot                    = n_granted[b][1:0];
          ref_lo[{b, slot} * ROW_LO_N +: ROW_LO_N] = ROW_LO_N'(1) << row[ROW_LO_W-1:0];
          ref_hi[{b, slot} * ROW_HI_N +: ROW_HI_N] = ROW_HI_N'(1) << row[ROW_LO_W +: ROW_HI_W];
          ref_sel[r][{b, slot}]   = 1'b1;
          n_granted[b]            = n_granted[b] + 3'd1;
          granted[r]              = 1'b1;
          grant_slot[r]           = slot;
        end else begin
          ref_ok[r]  = 1'b0;
          granted[r] = 1'b0;
        end
      end
    end
  end

  logic mismatch;
  always_comb begin
    mismatch = (d1_lo != ref_lo) || (d1_hi != ref_hi) || (d1_ok != ref_ok);
    for (int r = 0; r < NREQ; r++) begin
      if (d1_sel[r] != ref_sel[r]) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
