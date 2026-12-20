// Randomized equivalence test for prf_bank_arb (4-Bank x 3R/bank same-uop dedup + priority arbitration)
`default_nettype none

module eq_top import ttg_cfg_pkg::*; #(
  parameter int NVEC = 200000
);
  localparam int NREQ     = 19;
  localparam int NBANK    = PRF_BANK_NUM;
  localparam int K        = PRF_BANK_RD_PORTS;
  localparam int PAIR_N   = 2 * ALU_NUM;
  localparam int INT_W    = $clog2(PRF_NUM);
  localparam int BANK_W   = $clog2(NBANK);
  localparam int ROW_W    = INT_W - BANK_W;
  localparam int ROW_LO_W = ROW_W / 2;
  localparam int ROW_HI_W = ROW_W - ROW_LO_W;
  localparam int ROW_LO_N = 1 << ROW_LO_W;
  localparam int ROW_HI_N = 1 << ROW_HI_W;

  logic [NREQ-1:0]               req_valid;
  logic [INT_W-1:0]              req_preg   [NREQ];
  logic [NBANK*K*ROW_LO_N-1:0]   bank_rd_lo_flat;
  logic [NBANK*K*ROW_HI_N-1:0]   bank_rd_hi_flat;
  logic [ROW_LO_N-1:0]           bank_rd_lo [NBANK][K];
  logic [ROW_HI_N-1:0]           bank_rd_hi [NBANK][K];
  logic [NBANK*K-1:0]            rd_sel     [NREQ];
  logic [NREQ-1:0]               req_ok;

  prf_bank_arb #(.NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N)) u_dut (
    .req_valid  (req_valid),
    .req_preg   (req_preg),
    .bank_rd_lo (bank_rd_lo_flat),
    .bank_rd_hi (bank_rd_hi_flat),
    .rd_sel     (rd_sel),
    .req_ok     (req_ok)
  );

  for (genvar b = 0; b < NBANK; b++) begin : g_unp_b
    for (genvar k = 0; k < K; k++) begin : g_unp_k
      assign bank_rd_lo[b][k] = bank_rd_lo_flat[(b * K + k) * ROW_LO_N +: ROW_LO_N];
      assign bank_rd_hi[b][k] = bank_rd_hi_flat[(b * K + k) * ROW_HI_N +: ROW_HI_N];
    end
  end

  // Golden sequential reference matching trace-model Exu::ready() (same-uop src1 == src2 dedup only)
  logic [ROW_LO_N-1:0] ref_lo   [NBANK][K];
  logic [ROW_HI_N-1:0] ref_hi   [NBANK][K];
  logic [NBANK*K-1:0]  ref_sel  [NREQ];
  logic [NREQ-1:0]     ref_ok;

  always_comb begin
    int n_granted [NBANK];
    bit prev_granted;
    int prev_slot;
    for (int b = 0; b < NBANK; b++) begin
      n_granted[b] = 0;
      for (int k = 0; k < K; k++) begin
        ref_lo[b][k] = '0;
        ref_hi[b][k] = '0;
      end
    end
    for (int r = 0; r < NREQ; r++) begin
      ref_sel[r] = '0;
      ref_ok[r]  = 1'b1;
    end
    prev_granted = 1'b0;
    prev_slot    = 0;
    for (int r = 0; r < NREQ; r++) begin
      if (!req_valid[r]) begin
        prev_granted = 1'b0;
        prev_slot    = 0;
      end else begin
        int b;
        logic [ROW_W-1:0] row;
        bit same_uop_dup;
        int slot;
        b            = int'(req_preg[r][BANK_W-1:0]);
        row          = req_preg[r][INT_W-1:BANK_W];
        same_uop_dup = (r < PAIR_N) && ((r & 1) != 0) && req_valid[r - 1] && (req_preg[r - 1] == req_preg[r]);
`ifdef FAULT_INJ
        if (r == 5) same_uop_dup = 1'b0;
`endif
        if (same_uop_dup) begin
          if (prev_granted) begin
            ref_sel[r][b * K + prev_slot] = 1'b1;
          end else begin
            ref_ok[r] = 1'b0;
          end
        end else if (n_granted[b] < K) begin
          slot                     = n_granted[b];
          ref_lo[b][slot]          = ROW_LO_N'(1) << row[ROW_LO_W-1:0];
          ref_hi[b][slot]          = ROW_HI_N'(1) << row[ROW_LO_W +: ROW_HI_W];
          ref_sel[r][b * K + slot] = 1'b1;
          n_granted[b]             = n_granted[b] + 1;
          prev_granted             = 1'b1;
          prev_slot                = slot;
        end else begin
          ref_ok[r]    = 1'b0;
          prev_granted = 1'b0;
          prev_slot    = 0;
        end
      end
    end
  end

  initial begin
    int unsigned seed;
    longint unsigned total_reqs, total_dups, total_cancels;
    int mismatches;
    seed          = 32'h2026_1210;
    total_reqs    = 0;
    total_dups    = 0;
    total_cancels = 0;
    mismatches    = 0;

    for (int v = 0; v < NVEC; v++) begin
      // Mix high-contention same-bank/same-row stress patterns with full-random vectors
      int mode;
      mode = v % 4;
      for (int r = 0; r < NREQ; r++) begin
        seed = seed * 32'd1664525 + 32'd1013904223;
        if (mode == 0) begin
          // High density, full preg range
          req_valid[r] = (seed[31:29] != 3'd0);
          req_preg[r]  = seed[INT_W-1:0];
        end else if (mode == 1) begin
          // Heavy dedup + single-bank collision stress (4 rows, 1 bank)
          req_valid[r] = seed[31];
          req_preg[r]  = {4'd0, seed[3:2], 2'(v & 3)};
        end else if (mode == 2) begin
          // All 19 active across 2 banks, 8 rows
          req_valid[r] = 1'b1;
          req_preg[r]  = {3'd0, seed[5:3], 1'b0, seed[0]};
        end else begin
          // Sparse realistic traffic (~40% valid, small working set of 16 regs)
          req_valid[r] = (seed[31:28] < 4'd6);
          req_preg[r]  = {4'd0, seed[3:0]};
        end
        // Explicitly inject same-uop src1 == src2 duplicates (~25% of odd dual-source pairs)
        if ((r < PAIR_N) && ((r & 1) != 0) && (seed[27:26] == 2'd0)) begin
          req_preg[r] = req_preg[r - 1];
        end
      end
      #1;
      for (int b = 0; b < NBANK; b++) begin
        for (int k = 0; k < K; k++) begin
          if (!$onehot0(bank_rd_lo[b][k]) || !$onehot0(bank_rd_hi[b][k])) begin
            if (mismatches < 10)
              $display("MISMATCH v=%0d bank_rd_lo/hi[%0d][%0d] not onehot0: lo=%b hi=%b",
                       v, b, k, bank_rd_lo[b][k], bank_rd_hi[b][k]);
            mismatches++;
          end
          if (bank_rd_lo[b][k] !== ref_lo[b][k] || bank_rd_hi[b][k] !== ref_hi[b][k]) begin
            if (mismatches < 10)
              $display("MISMATCH v=%0d bank_rd[%0d][%0d] dut=(%b,%b) ref=(%b,%b)",
                       v, b, k, bank_rd_hi[b][k], bank_rd_lo[b][k], ref_hi[b][k], ref_lo[b][k]);
            mismatches++;
          end
        end
      end
      for (int r = 0; r < NREQ; r++) begin
        if (req_valid[r]) total_reqs++;
        if (req_valid[r] && !ref_ok[r]) total_cancels++;
        if (!$onehot0(rd_sel[r])) begin
          if (mismatches < 10) $display("MISMATCH v=%0d rd_sel[%0d] not onehot0: %b", v, r, rd_sel[r]);
          mismatches++;
        end
        if (rd_sel[r] !== ref_sel[r]) begin
          if (mismatches < 10)
            $display("MISMATCH v=%0d rd_sel[%0d] dut=%b ref=%b", v, r, rd_sel[r], ref_sel[r]);
          mismatches++;
        end
        if (req_ok[r] !== ref_ok[r]) begin
          if (mismatches < 10)
            $display("MISMATCH v=%0d req_ok[%0d] dut=%b ref=%b", v, r, req_ok[r], ref_ok[r]);
          mismatches++;
        end
        if (req_valid[r] && ref_ok[r] && (r < PAIR_N) && ((r & 1) != 0) &&
            req_valid[r - 1] && (req_preg[r - 1] == req_preg[r])) begin
          total_dups++;
        end
      end
    end

    if (mismatches == 0) begin
      $display("PASS prf_bank_arb: %0d vectors, %0d reqs, %0d same-uop dups, %0d cancels, 0 mismatches",
               NVEC, total_reqs, total_dups, total_cancels);
      $finish;
    end else begin
      $display("FAIL prf_bank_arb: %0d mismatches", mismatches);
      $fatal(1);
    end
  end
endmodule

`default_nettype wire
