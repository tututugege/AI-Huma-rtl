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

  logic [INT_W-1:0]           req_preg    [NREQ];
  logic [NREQ-1:0][NBANK-1:0] req_bank_oh;
  logic [PAIR_N/2-1:0]        pair_eq;

  for (genvar r = 0; r < NREQ; r++) begin : g_unp
    assign req_preg[r] = req_preg_flat[r*INT_W +: INT_W];
  end

  always_comb begin
    for (int r = 0; r < NREQ; r++)
      for (int b = 0; b < NBANK; b++)
        req_bank_oh[r][b] = (req_preg[r][BANK_W-1:0] == BANK_W'(b));
    for (int k = 0; k < PAIR_N / 2; k++)
      pair_eq[k] = (req_preg[2*k] == req_preg[2*k + 1]);
  end

  // Instantiate BOTH PRE_DEC=1 (Wave 10 production: PRE_PAIR_MASK=6'b111111) and PRE_DEC=0
  logic [NBANK*K*ROW_LO_N-1:0] d1_lo, d0_lo;
  logic [NBANK*K*ROW_HI_N-1:0] d1_hi, d0_hi;
  logic [NBANK*K*NREQ-1:0]     d1_grant, d0_grant;
  logic [NBANK*K-1:0]          d1_sel [NREQ], d0_sel [NREQ];
  logic [NREQ-1:0]             d1_ok, d0_ok;

  prf_bank_arb #(
    .NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N), .AGU_N(AGU_N),
    .PRE_DEC(1'b1), .PRE_PAIR_MASK({(PAIR_N/2){1'b1}})
  ) u_dut_pre (
    .req_valid(req_valid), .req_preg(req_preg), .req_bank_oh(req_bank_oh),
    .pair_eq(pair_eq), .pre_agu_row_eq('0), .pre_std_eq(1'b0),
    .pre_int_b_uniq('0), .pre_int_pr_p1('0), .pre_int_pr_p2('0),
    .bank_rd_lo(d1_lo), .bank_rd_hi(d1_hi), .bank_rd_grant(d1_grant), .rd_sel(d1_sel), .req_ok(d1_ok)
  );
  prf_bank_arb #(.NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N), .AGU_N(AGU_N), .PRE_DEC(1'b0)) u_dut_nopre (
    .req_valid(req_valid), .req_preg(req_preg), .req_bank_oh(req_bank_oh),
    .pair_eq(pair_eq), .pre_agu_row_eq('0), .pre_std_eq(1'b0),
    .pre_int_b_uniq('0), .pre_int_pr_p1('0), .pre_int_pr_p2('0),
    .bank_rd_lo(d0_lo), .bank_rd_hi(d0_hi), .bank_rd_grant(d0_grant), .rd_sel(d0_sel), .req_ok(d0_ok)
  );

  // Golden sequential behavioral specification (exact mirror of Exu::ready)
  function automatic int dup_group(int r);
    if (r < PAIR_N)         return r / 2;
    if (r < PAIR_N + AGU_N) return PAIR_N / 2;
    return (PAIR_N / 2) + 1;
  endfunction

  logic [NBANK*K*ROW_LO_N-1:0] ref_lo;
  logic [NBANK*K*ROW_HI_N-1:0] ref_hi;
  logic [NBANK*K*NREQ-1:0]     ref_grant;
  logic [NBANK*K-1:0]          ref_sel [NREQ];
  logic [NREQ-1:0]             ref_ok;

  always_comb begin
    logic [2:0]          n_granted [NBANK];
    logic [NREQ-1:0]     granted;
    logic [1:0]          grant_slot [NREQ];
    ref_lo    = '0;
    ref_hi    = '0;
    ref_grant = '0;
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
          ref_grant[{b, slot} * NREQ + r]          = 1'b1;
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
    mismatch = (d1_lo != ref_lo) || (d1_hi != ref_hi) || (d1_grant != ref_grant) || (d1_ok != ref_ok) ||
               (d0_lo != ref_lo) || (d0_hi != ref_hi) || (d0_grant != ref_grant) || (d0_ok != ref_ok);
    for (int r = 0; r < NREQ; r++) begin
      if ((d1_sel[r] != ref_sel[r]) || (d0_sel[r] != ref_sel[r])) mismatch = 1'b1;
    end
  end

  assign assume_ok = 1'b1;
  assign trigger   = mismatch;
endmodule

`default_nettype wire
