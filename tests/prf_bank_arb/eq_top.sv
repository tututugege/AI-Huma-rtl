// Directed + randomized equivalence test for prf_bank_arb (Wave 4E Rec-F: 4-Bank x 4R/bank + partitioned dedup)
`default_nettype none

module eq_top import ttg_cfg_pkg::*; #(
  parameter int NVEC = 200000
);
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

  logic [NREQ-1:0]                        req_valid;
  logic [INT_W-1:0]                       req_preg        [NREQ];
  logic [NREQ-1:0][NBANK-1:0]             req_bank_oh;
  logic [PAIR_N/2-1:0]                    pair_eq;
  logic [N_AGU_EQ-1:0]                    pre_agu_dup_cmp;
  logic                                   pre_std_dup_cmp;
  logic [NBANK-1:0][NREQ-1:PAIR_N]        pre_int_b_uniq;
  logic [NBANK-1:0][PAIR_N/2-1:0]         pre_int_pr_p1;
  logic [NBANK-1:0][PAIR_N/2-1:0]         pre_int_pr_p2;
  logic [NBANK*K*ROW_LO_N-1:0]            bank_rd_lo_flat;
  logic [NBANK*K*ROW_HI_N-1:0]            bank_rd_hi_flat;
  logic [ROW_LO_N-1:0]                    bank_rd_lo [NBANK][K];
  logic [ROW_HI_N-1:0]                    bank_rd_hi [NBANK][K];
  logic [NBANK*K-1:0]                     rd_sel     [NREQ];
  logic [NREQ-1:0]                        req_ok;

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

  prf_bank_arb #(.NREQ(NREQ), .NBANK(NBANK), .K(K), .PAIR_N(PAIR_N), .AGU_N(AGU_N)) u_dut (
    .req_valid       (req_valid),
    .req_preg        (req_preg),
    .req_bank_oh     (req_bank_oh),
    .pair_eq         (pair_eq),
    .pre_agu_dup_cmp (pre_agu_dup_cmp),
    .pre_std_dup_cmp (pre_std_dup_cmp),
    .pre_int_b_uniq  (pre_int_b_uniq),
    .pre_int_pr_p1   (pre_int_pr_p1),
    .pre_int_pr_p2   (pre_int_pr_p2),
    .bank_rd_lo      (bank_rd_lo_flat),
    .bank_rd_hi      (bank_rd_hi_flat),
    .rd_sel          (rd_sel),
    .req_ok          (req_ok)
  );

  for (genvar b = 0; b < NBANK; b++) begin : g_unp_b
    for (genvar k = 0; k < K; k++) begin : g_unp_k
      assign bank_rd_lo[b][k] = bank_rd_lo_flat[(b * K + k) * ROW_LO_N +: ROW_LO_N];
      assign bank_rd_hi[b][k] = bank_rd_hi_flat[(b * K + k) * ROW_HI_N +: ROW_HI_N];
    end
  end

  function automatic int dup_group(int r);
    if (r < PAIR_N)          return r / 2;
    if (r < PAIR_N + AGU_N)  return PAIR_N / 2;
    return (PAIR_N / 2) + 1;
  endfunction

  // Golden sequential reference matching trace-model Exu::ready() (Wave 4E Rec-F)
  logic [ROW_LO_N-1:0] ref_lo   [NBANK][K];
  logic [ROW_HI_N-1:0] ref_hi   [NBANK][K];
  logic [NBANK*K-1:0]  ref_sel  [NREQ];
  logic [NREQ-1:0]     ref_ok;

  always_comb begin
    int n_granted [NBANK];
    bit granted   [NREQ];
    int grant_slot[NREQ];
    for (int b = 0; b < NBANK; b++) begin
      n_granted[b] = 0;
      for (int k = 0; k < K; k++) begin
        ref_lo[b][k] = '0;
        ref_hi[b][k] = '0;
      end
    end
    for (int r = 0; r < NREQ; r++) begin
      ref_sel[r]    = '0;
      ref_ok[r]     = 1'b1;
      granted[r]    = 1'b0;
      grant_slot[r] = 0;
    end
    for (int r = 0; r < NREQ; r++) begin
      if (req_valid[r]) begin
        int b, g, slot;
        logic [ROW_W-1:0] row;
        bit is_dup, dup_granted;
        b           = int'(req_preg[r][BANK_W-1:0]);
        row         = req_preg[r][INT_W-1:BANK_W];
        g           = dup_group(r);
        is_dup      = 1'b0;
        dup_granted = 1'b0;
        slot        = 0;
        for (int j = 0; j < r; j++) begin
          if (req_valid[j] && (dup_group(j) == g) && (req_preg[j] == req_preg[r])) begin
            is_dup      = 1'b1;
            dup_granted = granted[j];
            slot        = grant_slot[j];
            break;
          end
        end
`ifdef FAULT_INJ
        if (`FAULT_INJ == 1 && r == 5)  is_dup = 1'b0; // break ALU same-uop dedup
        if (`FAULT_INJ == 2 && r == 16) is_dup = 1'b0; // break intra-AGU dedup
        if (`FAULT_INJ == 3 && r == 18) is_dup = 1'b0; // break intra-STD dedup
`endif
        if (is_dup) begin
          granted[r]    = dup_granted;
          grant_slot[r] = slot;
          if (dup_granted) begin
            ref_sel[r][b * K + slot] = 1'b1;
          end else begin
            ref_ok[r] = 1'b0;
          end
        end else if (n_granted[b] < K) begin
          slot                     = n_granted[b];
          ref_lo[b][slot]          = ROW_LO_N'(1) << row[ROW_LO_W-1:0];
          ref_hi[b][slot]          = ROW_HI_N'(1) << row[ROW_LO_W +: ROW_HI_W];
          ref_sel[r][b * K + slot] = 1'b1;
          n_granted[b]             = n_granted[b] + 1;
          granted[r]               = 1'b1;
          grant_slot[r]            = slot;
        end else begin
          ref_ok[r]  = 1'b0;
          granted[r] = 1'b0;
        end
      end
    end
  end

  int mismatches;

  task automatic clear_reqs();
    req_valid = '0;
    for (int r = 0; r < NREQ; r++) req_preg[r] = '0;
  endtask

  task automatic check_vec(input string tag, input int vid);
    #1;
    for (int b = 0; b < NBANK; b++) begin
      for (int k = 0; k < K; k++) begin
        if (!$onehot0(bank_rd_lo[b][k]) || !$onehot0(bank_rd_hi[b][k])) begin
          if (mismatches < 10)
            $display("MISMATCH %s[%0d] bank_rd_lo/hi[%0d][%0d] not onehot0: lo=%b hi=%b",
                     tag, vid, b, k, bank_rd_lo[b][k], bank_rd_hi[b][k]);
          mismatches++;
        end
        if (bank_rd_lo[b][k] !== ref_lo[b][k] || bank_rd_hi[b][k] !== ref_hi[b][k]) begin
          if (mismatches < 10)
            $display("MISMATCH %s[%0d] bank_rd[%0d][%0d] dut=(%b,%b) ref=(%b,%b)",
                     tag, vid, b, k, bank_rd_hi[b][k], bank_rd_lo[b][k], ref_hi[b][k], ref_lo[b][k]);
          mismatches++;
        end
      end
    end
    for (int r = 0; r < NREQ; r++) begin
      if (!$onehot0(rd_sel[r])) begin
        if (mismatches < 10) $display("MISMATCH %s[%0d] rd_sel[%0d] not onehot0: %b", tag, vid, r, rd_sel[r]);
        mismatches++;
      end
      if (rd_sel[r] !== ref_sel[r]) begin
        if (mismatches < 10)
          $display("MISMATCH %s[%0d] rd_sel[%0d] dut=%b ref=%b", tag, vid, r, rd_sel[r], ref_sel[r]);
        mismatches++;
      end
      if (req_ok[r] !== ref_ok[r]) begin
        if (mismatches < 10)
          $display("MISMATCH %s[%0d] req_ok[%0d] dut=%b ref=%b", tag, vid, r, req_ok[r], ref_ok[r]);
        mismatches++;
      end
    end
  endtask

  initial begin
    int unsigned seed;
    longint unsigned total_reqs, total_dups, total_cancels;
    seed          = 32'h2026_1220;
    total_reqs    = 0;
    total_dups    = 0;
    total_cancels = 0;
    mismatches    = 0;

    // ---- Directed Tests ----
    // D1: 3 ALU reads in bank 1 + all 5 AGUs reading same preg in bank 1 -> all 5 AGUs share slot 3, 0 cancels
    clear_reqs();
    req_valid[0] = 1'b1; req_preg[0] = 8'h05; // bank 1
    req_valid[2] = 1'b1; req_preg[2] = 8'h09; // bank 1
    req_valid[4] = 1'b1; req_preg[4] = 8'h0d; // bank 1
    for (int r = 12; r <= 16; r++) begin
      req_valid[r] = 1'b1; req_preg[r] = 8'h21; // bank 1 (all 5 same preg)
    end
    check_vec("D1_agu5_share_slot3", 1);
    if (req_ok !== {NREQ{1'b1}}) begin
      $display("DIRECTED FAIL D1: expected all ok, got %b", req_ok);
      mismatches++;
    end

    // D2: 4 ALU reads in bank 1 + all 5 AGUs reading same preg in bank 1 -> leader r=12 & all followers cancelled
    clear_reqs();
    req_valid[0] = 1'b1; req_preg[0] = 8'h05;
    req_valid[2] = 1'b1; req_preg[2] = 8'h09;
    req_valid[4] = 1'b1; req_preg[4] = 8'h0d;
    req_valid[6] = 1'b1; req_preg[6] = 8'h11;
    for (int r = 12; r <= 16; r++) begin
      req_valid[r] = 1'b1; req_preg[r] = 8'h21;
    end
    check_vec("D2_agu5_leader_cancel", 2);
    if (req_ok[16:12] !== 5'b00000) begin
      $display("DIRECTED FAIL D2: expected AGU 12..16 cancelled, got %b", req_ok[16:12]);
      mismatches++;
    end

    // D3: Mixed AGU duplicates (r=12,14,16 -> P1; r=13,15 -> P2) with 3 prior ALU reads in bank 2
    //     P1 wins slot 3 (r=12,14,16 ok); P2 overflows (r=13,15 cancelled)
    clear_reqs();
    req_valid[0] = 1'b1; req_preg[0] = 8'h06; // bank 2
    req_valid[2] = 1'b1; req_preg[2] = 8'h0a;
    req_valid[4] = 1'b1; req_preg[4] = 8'h0e;
    req_valid[12] = 1'b1; req_preg[12] = 8'h22; // P1
    req_valid[13] = 1'b1; req_preg[13] = 8'h26; // P2
    req_valid[14] = 1'b1; req_preg[14] = 8'h22; // P1 dup
    req_valid[15] = 1'b1; req_preg[15] = 8'h26; // P2 dup
    req_valid[16] = 1'b1; req_preg[16] = 8'h22; // P1 dup
    check_vec("D3_agu_mixed_leader_cancel", 3);
    if (req_ok[16:12] !== 5'b10101) begin
      $display("DIRECTED FAIL D3: expected 10101, got %b", req_ok[16:12]);
      mismatches++;
    end

    // D4: Intra-STD dedup (r=17,18 same preg): 3 prior hits -> both ok; 4 prior hits -> both cancelled
    clear_reqs();
    req_valid[0] = 1'b1; req_preg[0] = 8'h07; // bank 3
    req_valid[2] = 1'b1; req_preg[2] = 8'h0b;
    req_valid[4] = 1'b1; req_preg[4] = 8'h0f;
    req_valid[17] = 1'b1; req_preg[17] = 8'h33;
    req_valid[18] = 1'b1; req_preg[18] = 8'h33;
    check_vec("D4a_std2_share", 4);
    if (req_ok[18:17] !== 2'b11) begin
      $display("DIRECTED FAIL D4a: expected 11, got %b", req_ok[18:17]);
      mismatches++;
    end
    req_valid[6] = 1'b1; req_preg[6] = 8'h13; // 4th hit in bank 3
    check_vec("D4b_std2_cancel", 5);
    if (req_ok[18:17] !== 2'b00) begin
      $display("DIRECTED FAIL D4b: expected 00, got %b", req_ok[18:17]);
      mismatches++;
    end

    // D5: ALU same-uop dedup vs NO cross-uop ALU dedup (5 ALU ports read same preg -> 4 granted, 5th cancelled)
    clear_reqs();
    req_valid[0] = 1'b1; req_preg[0] = 8'h14; // bank 0, pair 0
    req_valid[1] = 1'b1; req_preg[1] = 8'h14; // same-uop dup of 0 -> shares slot 0
    req_valid[2] = 1'b1; req_preg[2] = 8'h14; // cross-uop -> slot 1
    req_valid[4] = 1'b1; req_preg[4] = 8'h14; // cross-uop -> slot 2
    req_valid[6] = 1'b1; req_preg[6] = 8'h14; // cross-uop -> slot 3
    req_valid[8] = 1'b1; req_preg[8] = 8'h14; // cross-uop -> overflow! cancelled
    req_valid[9] = 1'b1; req_preg[9] = 8'h14; // same-uop dup of cancelled 8 -> cancelled!
    check_vec("D5_alu_no_cross_uop", 6);
    if (req_ok[9:0] !== 10'b00_1111_1111) begin
      $display("DIRECTED FAIL D5: expected 0011111111, got %b", req_ok[9:0]);
      mismatches++;
    end

    // D6: Cross-group isolation (ALU -> AGU -> STD same preg must NOT dedup across group boundary)
    clear_reqs();
    req_valid[0]  = 1'b1; req_preg[0]  = 8'h18; // ALU slot 0
    req_valid[2]  = 1'b1; req_preg[2]  = 8'h18; // ALU slot 1
    req_valid[4]  = 1'b1; req_preg[4]  = 8'h18; // ALU slot 2
    req_valid[12] = 1'b1; req_preg[12] = 8'h18; // AGU leader -> slot 3 (NOT deduped with ALU)
    req_valid[14] = 1'b1; req_preg[14] = 8'h18; // AGU follower -> shares slot 3
    req_valid[17] = 1'b1; req_preg[17] = 8'h18; // STD leader -> overflow! (NOT deduped with AGU)
    req_valid[18] = 1'b1; req_preg[18] = 8'h18; // STD follower -> cancelled with STD leader
    check_vec("D6_cross_group_isolation", 7);
    if (req_ok[18:12] !== 7'b00_11111) begin
      $display("DIRECTED FAIL D6: expected 0011111, got %b", req_ok[18:12]);
      mismatches++;
    end

    // D7: Invalid earlier AGU (r=12 invalid, r=13 valid leader, r=15 dup of r=13)
    clear_reqs();
    req_valid[0]  = 1'b1; req_preg[0]  = 8'h04;
    req_valid[2]  = 1'b1; req_preg[2]  = 8'h08;
    req_valid[4]  = 1'b1; req_preg[4]  = 8'h0c;
    req_valid[12] = 1'b0; req_preg[12] = 8'h40; // invalid!
    req_valid[13] = 1'b1; req_preg[13] = 8'h40; // becomes unique leader -> slot 3
    req_valid[15] = 1'b1; req_preg[15] = 8'h40; // shares slot 3 with r=13
    check_vec("D7_invalid_earlier_agu", 8);
    if (req_ok !== {NREQ{1'b1}} || rd_sel[13] !== rd_sel[15] || rd_sel[13] == '0) begin
      $display("DIRECTED FAIL D7: ok=%b sel13=%b sel15=%b", req_ok, rd_sel[13], rd_sel[15]);
      mismatches++;
    end

    // ---- Randomized Equivalence Tests ----
    for (int v = 0; v < NVEC; v++) begin
      int mode;
      mode = v % 5;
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
        end else if (mode == 3) begin
          // Sparse realistic traffic (~40% valid, small working set of 16 regs)
          req_valid[r] = (seed[31:28] < 4'd6);
          req_preg[r]  = {4'd0, seed[3:0]};
        end else begin
          // AGU/STD heavy burst on single bank with high intra-group duplication
          req_valid[r] = (r >= PAIR_N) ? (seed[31:30] != 2'd0) : seed[31];
          req_preg[r]  = {4'd0, seed[2:1], 2'(v & 3)};
        end
        // Explicitly inject same-uop src1 == src2 duplicates (~25% of odd dual-source pairs)
        if ((r < PAIR_N) && ((r & 1) != 0) && (seed[27:26] == 2'd0)) begin
          req_preg[r] = req_preg[r - 1];
        end
        // Explicitly inject intra-AGU / intra-STD duplicates
        if ((r > PAIR_N) && (r < PAIR_N + AGU_N) && (seed[25:24] == 2'd0)) begin
          req_preg[r] = req_preg[PAIR_N + (seed[23:22] % (r - PAIR_N))];
        end
        if ((r == PAIR_N + AGU_N + 1) && (seed[25:24] == 2'd0)) begin
          req_preg[r] = req_preg[r - 1];
        end
      end
      check_vec("RAND", v);
      for (int r = 0; r < NREQ; r++) begin
        if (req_valid[r]) total_reqs++;
        if (req_valid[r] && !ref_ok[r]) total_cancels++;
        if (req_valid[r] && ref_ok[r]) begin
          int g = dup_group(r);
          for (int j = 0; j < r; j++) begin
            if (req_valid[j] && (dup_group(j) == g) && (req_preg[j] == req_preg[r])) begin
              total_dups++;
              break;
            end
          end
        end
      end
    end

    if (mismatches == 0) begin
      $display("PASS prf_bank_arb: 8 directed + %0d random vectors, %0d reqs, %0d group dups, %0d cancels, 0 mismatches",
               NVEC, total_reqs, total_dups, total_cancels);
      $finish;
    end else begin
      $display("FAIL prf_bank_arb: %0d mismatches", mismatches);
      $fatal(1);
    end
  end
endmodule

`default_nettype wire
