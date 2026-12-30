// Randomized + directed equivalence test for EXP-121 banked FP PRF:
//   prf_fp_bank_arb (10R -> 2B x 4R, 7 same-uop comps, zero cross-uop dedup, K=4 zero FMA livelock)
//   + prf_fp (160 x 64b, 2B x 4R banked read, 4B x 2W banked write, per-bank 2-lane WB bypass + 5-lane live bypass)
// compared cycle-by-cycle against a golden flat 160 x 10R x 6W behavioral FP register file & reference arbiter.
`default_nettype none

module eq_top
  import ttg_cfg_pkg::*;
  import fp_pkg::*;
#(
  parameter int NVEC = 200000
);
  localparam int NRD      = 10;
  localparam int RD_NBANK = FPRF_RD_BANK_NUM;
  localparam int RD_K     = FPRF_RD_BANK_PORTS;
  localparam int WR_NBANK = FPRF_WR_BANK_NUM;
  localparam int WR_K     = FPRF_WR_BANK_PORTS;
  localparam int BYP_NUM  = 1 + LSU_LOAD_WB_WIDTH;
  localparam int FP_W     = $clog2(FPRF_NUM);
  localparam int RD_TOT   = RD_NBANK * RD_K;
  localparam int WR_TOT   = WR_NBANK * WR_K;
  localparam int RD_ROW_N = FPRF_NUM / RD_NBANK;
  localparam int RD_LO_N  = 8;
  localparam int RD_HI_N  = (RD_ROW_N + RD_LO_N - 1) / RD_LO_N;
  localparam int WR_BANK_W = $clog2(WR_NBANK);
  localparam int WR_ROW_W  = FP_W - WR_BANK_W;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // ---- DUT inputs ----
  logic [NRD-1:0]                   arb_req_valid;
  logic [FP_W-1:0]                  arb_req_preg   [NRD];
  logic [RD_TOT*RD_LO_N-1:0]        dut_bank_rd_lo;
  logic [RD_TOT*RD_HI_N-1:0]        dut_bank_rd_hi;
  logic [RD_TOT-1:0]                dut_rd_sel     [NRD];
  logic [NRD-1:0]                   dut_req_ok;

  logic [WR_TOT-1:0]                wr_wen;
  logic [WR_ROW_W-1:0]              wr_row         [WR_TOT];
  logic [FW-1:0]                    wr_data        [WR_TOT];
  logic [BYP_NUM-1:0]               byp_wen;
  logic [PRF_IDX_WIDTH-1:0]         byp_dest_preg  [BYP_NUM];
  logic [FW-1:0]                    byp_fresult    [BYP_NUM];
  logic [NRD-1:0]                   rd_en;
  logic [PRF_IDX_WIDTH-1:0]         rd_preg        [NRD];
  logic [FW-1:0]                    dut_rd_data    [NRD];

  // Production pre-decoded FP qualifiers (mirrors iss_rr_reg)
  logic [RD_NBANK-1:0][NRD-1:0] arb_pre_b_req, arb_pre_is_unique;
  logic [6:0]                   arb_pre_dup_cmp;

  always_comb begin
    arb_pre_dup_cmp[0] = arb_req_valid[0] && (arb_req_preg[0] == arb_req_preg[1]);
    arb_pre_dup_cmp[1] = arb_req_valid[0] && (arb_req_preg[0] == arb_req_preg[2]);
    arb_pre_dup_cmp[2] = arb_req_valid[1] && (arb_req_preg[1] == arb_req_preg[2]);
    arb_pre_dup_cmp[3] = arb_req_valid[3] && (arb_req_preg[3] == arb_req_preg[4]);
    arb_pre_dup_cmp[4] = arb_req_valid[3] && (arb_req_preg[3] == arb_req_preg[5]);
    arb_pre_dup_cmp[5] = arb_req_valid[4] && (arb_req_preg[4] == arb_req_preg[5]);
    arb_pre_dup_cmp[6] = arb_req_valid[6] && (arb_req_preg[6] == arb_req_preg[7]);
    for (int b = 0; b < RD_NBANK; b++) begin
      for (int r = 0; r < NRD; r++) begin
        arb_pre_b_req[b][r] = arb_req_valid[r] && (arb_req_preg[r][0] == b[0]);
      end
      arb_pre_is_unique[b][0] = arb_pre_b_req[b][0];
      arb_pre_is_unique[b][1] = arb_pre_b_req[b][1] && !arb_pre_dup_cmp[0];
      arb_pre_is_unique[b][2] = arb_pre_b_req[b][2] && !(arb_pre_dup_cmp[1] | arb_pre_dup_cmp[2]);
      arb_pre_is_unique[b][3] = arb_pre_b_req[b][3];
      arb_pre_is_unique[b][4] = arb_pre_b_req[b][4] && !arb_pre_dup_cmp[3];
      arb_pre_is_unique[b][5] = arb_pre_b_req[b][5] && !(arb_pre_dup_cmp[4] | arb_pre_dup_cmp[5]);
      arb_pre_is_unique[b][6] = arb_pre_b_req[b][6];
      arb_pre_is_unique[b][7] = arb_pre_b_req[b][7] && !arb_pre_dup_cmp[6];
      arb_pre_is_unique[b][8] = arb_pre_b_req[b][8];
      arb_pre_is_unique[b][9] = arb_pre_b_req[b][9];
    end
  end

  prf_fp_bank_arb u_arb (
    .req_valid     (arb_req_valid),
    .pre_b_req     (arb_pre_b_req),
    .pre_is_unique (arb_pre_is_unique),
    .pre_dup_cmp   (arb_pre_dup_cmp),
    .req_preg      (arb_req_preg),
    .bank_rd_lo    (dut_bank_rd_lo),
    .bank_rd_hi    (dut_bank_rd_hi),
    .rd_sel        (dut_rd_sel),
    .req_ok        (dut_req_ok)
  );

  prf_fp u_fp (
    .clk           (clk),
    .rst_n         (rst_n),
    .wr_wen        (wr_wen),
    .wr_row        (wr_row),
    .wr_data       (wr_data),
    .bank_rd_lo    (dut_bank_rd_lo),
    .bank_rd_hi    (dut_bank_rd_hi),
    .rd_sel        (dut_rd_sel),
    .byp_wen       (byp_wen),
    .byp_dest_preg (byp_dest_preg),
    .byp_fresult   (byp_fresult),
    .rd_en         (rd_en),
    .rd_preg       (rd_preg),
    .rd_data       (dut_rd_data)
  );

  // ---- Golden flat 160 x 10R x 6W behavioral reference model ----
  logic [FW-1:0] gold_rf [FPRF_NUM];

  // PRNG (64-bit xorshift*)
  logic [63:0] rng_s = 64'h9e37_79b9_7f4a_7c15;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng_s;
    x ^= x >> 12;
    x ^= x << 25;
    x ^= x >> 27;
    rng_s = x;
    return x * 64'h2545_f491_4f6c_dd1d;
  endfunction

  function automatic int uop_grp_of(int r);
    if (r < 3) return 0;
    if (r < 6) return 1;
    if (r < 8) return 2;
    return (r == 8) ? 3 : 4;
  endfunction

  // Golden reference arbiter (exact match to Exu::ready() fixed priority + same-uop dedup only)
  function automatic logic [NRD-1:0] ref_bank_arb(
    input logic [NRD-1:0] req_v,
    input logic [FP_W-1:0] req_p [NRD]
  );
    int b_cnt [RD_NBANK];
    logic [NRD-1:0] ok;
    for (int b = 0; b < RD_NBANK; b++) b_cnt[b] = 0;
    ok = '0;
    for (int r = 0; r < NRD; r++) begin
      if (!req_v[r]) begin
        ok[r] = 1'b1;
      end else begin
        bit is_dup = 1'b0;
        bit dup_ok = 1'b0;
        int grp_r  = uop_grp_of(r);
        for (int j = 0; j < r; j++) begin
          if (req_v[j] && (uop_grp_of(j) == grp_r) && (req_p[j] == req_p[r])) begin
            is_dup = 1'b1;
            dup_ok = ok[j];
            break;
          end
        end
        if (is_dup) begin
          ok[r] = dup_ok;
        end else begin
          int b = int'(req_p[r][0]);
          if (b_cnt[b] < RD_K) begin
            b_cnt[b]++;
            ok[r] = 1'b1;
          end else begin
            ok[r] = 1'b0;
          end
        end
      end
    end
    return ok;
  endfunction

  // Coverage counters
  longint cov_bank_cancel  = 0;
  longint cov_same_uop_dup = 0;
  longint cov_x_uop_nodup  = 0;
  longint cov_wb_byp       = 0;
  longint cov_fu_byp       = 0;
  longint cov_both_byp     = 0;
  longint cov_2w_same_bank = 0;
  longint cov_fp0_3src     = 0;
  longint errs             = 0;

  task automatic drive_and_check(input int cyc);
    logic [63:0] r0, r1, r2;
    bit wr_used_tag [FPRF_NUM];
    bit byp_used_tag [FPRF_NUM];
    int bank_wr_n [WR_NBANK];
    logic [NRD-1:0] ref_ok;
    logic [FW-1:0]  ref_rdata [NRD];
    logic [NRD-1:0] bypassed_mask;

    // 1. Generate up to 6 valid FP writes obeying 4B x 2W_sh_2fpu (<=2/bank, unique tags)
    for (int p = 0; p < FPRF_NUM; p++) begin
      wr_used_tag[p]  = 1'b0;
      byp_used_tag[p] = 1'b0;
    end
    for (int b = 0; b < WR_NBANK; b++) bank_wr_n[b] = 0;
    wr_wen = '0;
    for (int bk = 0; bk < WR_TOT; bk++) begin
      wr_row[bk]  = '0;
      wr_data[bk] = '0;
    end

    if (cyc == 0) begin
      // Directed: all 4 write banks receive 2 writes simultaneously (8 lanes, testing 2W/bank decode)
      for (int b = 0; b < WR_NBANK; b++) begin
        for (int k = 0; k < WR_K; k++) begin
          int pid = (k == 0) ? b : (FPRF_NUM - 4 + b);
          int bk  = b * WR_K + k;
          wr_wen[bk]        = 1'b1;
          wr_row[bk]        = WR_ROW_W'(pid >> WR_BANK_W);
          wr_data[bk]       = 64'hA000_0000_0000_0000 | 64'(pid * 17 + 3);
          wr_used_tag[pid]  = 1'b1;
          bank_wr_n[b]++;
        end
      end
    end else begin
      int n_try;
      n_try = (cyc < 32) ? 8 : 6;
      for (int w = 0; w < n_try; w++) begin
        r0 = next_rng();
        if (r0[0] || (cyc < 32)) begin
          int pid;
          int b;
          pid = int'(r0[15:8]) % FPRF_NUM;
          b   = pid & (WR_NBANK - 1);
          if (!wr_used_tag[pid] && (bank_wr_n[b] < WR_K)) begin
            int bk;
            bk               = b * WR_K + bank_wr_n[b];
            wr_wen[bk]       = 1'b1;
            wr_row[bk]       = WR_ROW_W'(pid >> WR_BANK_W);
            wr_data[bk]      = next_rng();
            wr_used_tag[pid] = 1'b1;
            bank_wr_n[b]++;
          end
        end
      end
    end
    for (int b = 0; b < WR_NBANK; b++) begin
      if (bank_wr_n[b] == 2) cov_2w_same_bank++;
    end

    // 2. Generate 5 live bypass lanes (FDIV + 4 LSU loads, unique tags, may collide with WB write!)
    byp_wen = '0;
    for (int k = 0; k < BYP_NUM; k++) begin
      byp_dest_preg[k] = '0;
      byp_fresult[k]   = '0;
      r0 = next_rng();
      if ((r0[2:0] == 3'd0) || (cyc == 2)) begin
        int pid = (cyc == 2 && k == 0) ? 0 : (int'(r0[15:8]) % FPRF_NUM);
        if (!byp_used_tag[pid]) begin
          byp_wen[k]        = 1'b1;
          byp_dest_preg[k]  = PRF_IDX_WIDTH'(FP_TAG_BASE + pid);
          byp_fresult[k]    = next_rng() ^ 64'h55AA_55AA_55AA_55AA;
          byp_used_tag[pid] = 1'b1;
        end
      end
    end

    // 3. Generate 10 read requests with rich bank conflicts, same-uop dups, cross-uop matches, and bypasses
    rd_en         = '0;
    arb_req_valid = '0;
    bypassed_mask = '0;
    for (int r = 0; r < NRD; r++) begin
      rd_preg[r]      = '0;
      arb_req_preg[r] = '0;
    end

    if (cyc == 1) begin
      // Directed: all 10 lanes read bank 0 (distinct tags) -> r=0..3 ok, r=4..9 cancel!
      for (int r = 0; r < NRD; r++) begin
        int pid = r * 2;
        rd_en[r]         = 1'b1;
        rd_preg[r]       = PRF_IDX_WIDTH'(FP_TAG_BASE + pid);
        arb_req_preg[r]  = FP_W'(pid);
        arb_req_valid[r] = 1'b1;
      end
    end else if (cyc == 2) begin
      // Directed: FP0 reads 3 copies of tag 0 (live+WB bypass collision), FP1 reads 3 copies of bank-0 tag 2,
      // FP2 reads 2 copies of bank-0 tag 4, STD0 reads bank-0 tag 6, STD1 reads bank-0 tag 8 -> tests dedup & bypass!
      int pids [NRD] = '{0, 0, 0, 2, 2, 2, 4, 4, 6, 8};
      for (int r = 0; r < NRD; r++) begin
        rd_en[r]         = 1'b1;
        rd_preg[r]       = PRF_IDX_WIDTH'(FP_TAG_BASE + pids[r]);
        arb_req_preg[r]  = FP_W'(pids[r]);
      end
    end else if (cyc == 3) begin
      // Directed: cross-uop same tag MUST NOT dedup! FP0..STD1 all read tag 10 -> 4 unique uops take 4 ports, STD1 cancels!
      int pids [NRD] = '{10, 12, 14, 10, 16, 18, 10, 20, 10, 10};
      for (int r = 0; r < NRD; r++) begin
        rd_en[r]        = 1'b1;
        rd_preg[r]      = PRF_IDX_WIDTH'(FP_TAG_BASE + pids[r]);
        arb_req_preg[r] = FP_W'(pids[r]);
      end
    end else begin
      bit force_same_bank;
      bit forced_bank;
      r1 = next_rng();
      force_same_bank = (r1[1:0] == 2'b00);
      forced_bank     = r1[2];
      for (int r = 0; r < NRD; r++) begin
        r2 = next_rng();
        if (r2[3:0] != 4'd0) begin
          rd_en[r] = 1'b1;
          if (r2[7:4] == 4'hF) begin
            // INT tag (< 256) or disabled FP read
            rd_preg[r]      = PRF_IDX_WIDTH'(r2[15:8]);  // 0..255 (< FP_TAG_BASE)
            arb_req_preg[r] = '0;
          end else begin
            int pid;
            int grp_base;
            grp_base = (r < 3) ? 0 : (r < 6) ? 3 : (r < 8) ? 6 : r;
            // 20% chance of same-uop duplicate with an earlier source in same uop
            if ((r > grp_base) && (r2[10:8] == 3'd0) && rd_en[grp_base] &&
                (rd_preg[grp_base] >= PRF_IDX_WIDTH'(FP_TAG_BASE))) begin
              pid = int'(rd_preg[grp_base]) - FP_TAG_BASE;
            end else if ((r > 0) && (r2[10:8] == 3'd1) && rd_en[0] &&
                         (rd_preg[0] >= PRF_IDX_WIDTH'(FP_TAG_BASE))) begin
              // Cross-uop same tag (verifies NO cross-uop dedup!)
              pid = int'(rd_preg[0]) - FP_TAG_BASE;
            end else begin
              pid = int'(r2[23:16]) % FPRF_NUM;
              if (force_same_bank) pid = (pid & ~1) | int'(forced_bank);
            end
            rd_preg[r]      = PRF_IDX_WIDTH'(FP_TAG_BASE + pid);
            arb_req_preg[r] = FP_W'(pid);
          end
        end
      end
    end

    // Compute exact bypass-before-bank-arb req_valid (matching Exu::ready() / iss_rr_reg)
    for (int r = 0; r < NRD; r++) begin
      bit in_fp   = rd_en[r] && (rd_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) &&
                    (rd_preg[r] < PRF_IDX_WIDTH'(TAG_NUM));
      int pid     = in_fp ? (int'(rd_preg[r]) - FP_TAG_BASE) : 0;
      bit hit_wb  = in_fp && wr_used_tag[pid];
      bit hit_fu  = in_fp && byp_used_tag[pid];
      bypassed_mask[r] = hit_wb || hit_fu;
      arb_req_valid[r] = in_fp && !bypassed_mask[r];
      if (hit_wb && hit_fu) cov_both_byp++;
      else if (hit_fu)      cov_fu_byp++;
      else if (hit_wb)      cov_wb_byp++;
    end
    if (arb_req_valid[0] && arb_req_valid[1] && arb_req_valid[2]) cov_fp0_3src++;

    // Track same-uop dup & cross-uop non-dup coverage
    for (int r = 0; r < NRD; r++) begin
      if (arb_req_valid[r]) begin
        for (int j = 0; j < r; j++) begin
          if (arb_req_valid[j] && (arb_req_preg[j] == arb_req_preg[r])) begin
            if (uop_grp_of(j) == uop_grp_of(r)) cov_same_uop_dup++;
            else                                cov_x_uop_nodup++;
          end
        end
      end
    end

    #1; // settle combinational logic

    // 4. Verify arbiter req_ok bit-for-bit against reference model + FP0 never-cancel invariant
    ref_ok = ref_bank_arb(arb_req_valid, arb_req_preg);
    if (dut_req_ok !== ref_ok) begin
      $display("FAIL cyc=%0d arb req_ok mismatch: dut=%b ref=%b req_v=%b",
               cyc, dut_req_ok, ref_ok, arb_req_valid);
      errs++;
    end
    if (dut_req_ok[3:0] !== 4'b1111) begin
      $display("FAIL cyc=%0d FP0/r<4 cancel violation: dut_req_ok=%b", cyc, dut_req_ok);
      errs++;
    end
    if ((~dut_req_ok) != '0) cov_bank_cancel++;

    // 5. Verify flat golden 160x10Rx6W read data vs banked DUT prf_fp on EVERY granted / bypassed lane
    for (int r = 0; r < NRD; r++) begin
      if (!rd_en[r]) begin
        ref_rdata[r] = '0;
      end else begin
        bit hit_fu = 1'b0;
        bit hit_wb = 1'b0;
        logic [FW-1:0] fu_val = '0;
        logic [FW-1:0] wb_val = '0;
        for (int k = 0; k < BYP_NUM; k++) begin
          if (byp_wen[k] && (byp_dest_preg[k] == rd_preg[r])) begin
            hit_fu = 1'b1;
            fu_val = byp_fresult[k];
          end
        end
        if (rd_preg[r] >= PRF_IDX_WIDTH'(FP_TAG_BASE)) begin
          int pid = int'(rd_preg[r]) - FP_TAG_BASE;
          int b   = pid & (WR_NBANK - 1);
          int row = pid >> WR_BANK_W;
          for (int k = 0; k < WR_K; k++) begin
            int bk = b * WR_K + k;
            if (wr_wen[bk] && (wr_row[bk] == WR_ROW_W'(row))) begin
              hit_wb = 1'b1;
              wb_val = wr_data[bk];
            end
          end
          ref_rdata[r] = hit_fu ? fu_val : (hit_wb ? wb_val : gold_rf[pid]);
        end else begin
          ref_rdata[r] = hit_fu ? fu_val : '0;
        end
      end

      // For non-cancelled lanes (including bypassed, disabled, and INT-tag lanes), output must match bit-exact
      if (!arb_req_valid[r] || ref_ok[r]) begin
        if (dut_rd_data[r] !== ref_rdata[r]) begin
          $display("FAIL cyc=%0d r=%0d rd_data mismatch: dut=%h ref=%h en=%b preg=%0d arb_v=%b ok=%b sel=%b",
                   cyc, r, dut_rd_data[r], ref_rdata[r], rd_en[r], rd_preg[r],
                   arb_req_valid[r], dut_req_ok[r], dut_rd_sel[r]);
          errs++;
        end
      end
    end

    if (errs >= 10) begin
      $display("ABORTING after %0d errors at cyc=%0d", errs, cyc);
      $fatal(1);
    end

    // 6. Clock edge: commit writes into both DUT and golden flat RF
    @(posedge clk);
    for (int b = 0; b < WR_NBANK; b++) begin
      for (int k = 0; k < WR_K; k++) begin
        int bk = b * WR_K + k;
        if (wr_wen[bk]) begin
          int pid = (int'(wr_row[bk]) << WR_BANK_W) | b;
          if (pid < FPRF_NUM) gold_rf[pid] = wr_data[bk];
        end
      end
    end
    #1;
  endtask

  initial begin
    for (int p = 0; p < FPRF_NUM; p++) gold_rf[p] = '0;
    arb_req_valid = '0;
    wr_wen        = '0;
    byp_wen       = '0;
    rd_en         = '0;
    for (int r = 0; r < NRD; r++) begin
      arb_req_preg[r] = '0;
      rd_preg[r]      = '0;
    end
    for (int bk = 0; bk < WR_TOT; bk++) begin
      wr_row[bk]  = '0;
      wr_data[bk] = '0;
    end
    for (int k = 0; k < BYP_NUM; k++) begin
      byp_dest_preg[k] = '0;
      byp_fresult[k]   = '0;
    end

    // Reset
    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    // Pre-populate all 160 registers with distinct non-zero patterns via banked writes (20 cycles x 8 writes)
    for (int pass = 0; pass < (FPRF_NUM / WR_TOT); pass++) begin
      wr_wen = '0;
      for (int b = 0; b < WR_NBANK; b++) begin
        for (int k = 0; k < WR_K; k++) begin
          int row = pass * WR_K + k;
          int pid = (row << WR_BANK_W) | b;
          int bk  = b * WR_K + k;
          if (pid < FPRF_NUM) begin
            wr_wen[bk]   = 1'b1;
            wr_row[bk]   = WR_ROW_W'(row);
            wr_data[bk]  = 64'hF160_0000_0000_0000 ^ (64'(pid) * 64'h0101_0001_0001_0001);
            gold_rf[pid] = wr_data[bk];
          end
        end
      end
      @(posedge clk);
      #1;
    end
    wr_wen = '0;

    // Run directed + randomized cycles
    for (int c = 0; c < NVEC; c++) begin
      drive_and_check(c);
    end

    if (errs != 0) begin
      $display("FAIL fp160_banked_eq: %0d errors in %0d cycles", errs, NVEC);
      $fatal(1);
    end
    if (cov_bank_cancel == 0 || cov_same_uop_dup == 0 || cov_x_uop_nodup == 0 ||
        cov_wb_byp == 0 || cov_fu_byp == 0 || cov_both_byp == 0 ||
        cov_2w_same_bank == 0 || cov_fp0_3src == 0) begin
      $display("FAIL fp160_banked_eq: incomplete coverage: cancel=%0d dup=%0d xnodup=%0d wb=%0d fu=%0d both=%0d w2=%0d fp0_3=%0d",
               cov_bank_cancel, cov_same_uop_dup, cov_x_uop_nodup,
               cov_wb_byp, cov_fu_byp, cov_both_byp, cov_2w_same_bank, cov_fp0_3src);
      $fatal(1);
    end
    $display("PASS fp160_banked_eq: %0d cyc, 0 errors (cancel=%0d dup=%0d xnodup=%0d wb_byp=%0d fu_byp=%0d both_byp=%0d 2w_bank=%0d fp0_3src=%0d)",
             NVEC, cov_bank_cancel, cov_same_uop_dup, cov_x_uop_nodup,
             cov_wb_byp, cov_fu_byp, cov_both_byp, cov_2w_same_bank, cov_fp0_3src);
    $finish;
  end
endmodule

`default_nettype wire
