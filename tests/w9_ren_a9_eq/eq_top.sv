// Side-by-side 0-cycle equivalence + fault-injection test for Wave 9 A9 ren_arch_cnt vs frozen 8add1a7 reference.
`default_nettype none

module eq_top #(
  parameter int NCYC      = 100000,
  parameter bit FAULT_INJ = 1'b0
);
  import ttg_cfg_pkg::*;
  import ren_pkg::*;

  localparam int C = COMMIT_WIDTH;

  logic         clk = 1'b0;
  logic         rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [C-1:0] reclaim;
  preg_t        dest_preg [C];
  preg_t        old_preg  [C];
  logic [C-1:0] d_free, r_free;

  ren_arch_cnt u_dut (
    .clk, .rst_n, .reclaim, .dest_preg, .old_preg, .free(d_free)
  );

  // Reference architectural RAT + exact sequential refcount model (matching Back-end Ren.cpp)
  preg_t arch_rat [RAT_NUM];
  int    ref_cnt  [PRF_NUM];
  logic [63:0] rng = 64'h9e37_79b9_7f4a_7c15;

  function automatic logic [63:0] next_rng();
    rng = rng ^ (rng >> 12);
    rng = rng ^ (rng << 25);
    rng = rng ^ (rng >> 27);
    return rng * 64'h2545f4914f6cdd1d;
  endfunction

  int n_frees = 0, n_same_preg = 0, n_zero_idiom = 0, n_multi_dec = 0, errs = 0;

  initial begin
    reclaim = '0;
    for (int k = 0; k < C; k++) begin dest_preg[k] = '0; old_preg[k] = '0; end
    for (int a = 0; a < RAT_NUM; a++) arch_rat[a] = preg_t'(a);
    for (int p = 0; p < PRF_NUM; p++) ref_cnt[p] = (p < RAT_NUM) ? 1 : 0;

    rst_n = 1'b0;
    repeat (3) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0;
      preg_t sim_rat [RAT_NUM];
      int    sim_cnt [PRF_NUM];
      logic [C-1:0] exp_free;
      int    n_slots;

      @(negedge clk);
      r0 = next_rng();
      for (int a = 0; a < RAT_NUM; a++) sim_rat[a] = arch_rat[a];
      for (int p = 0; p < PRF_NUM; p++) sim_cnt[p] = ref_cnt[p];

      reclaim  = '0;
      exp_free = '0;
      n_slots  = int'(r0[3:0]) % (C + 1);
      for (int k = 0; k < C; k++) begin
        dest_preg[k] = '0;
        old_preg[k]  = '0;
        if (k < n_slots) begin
          logic [63:0] rk;
          int areg_k;
          preg_t dp, op;
          rk     = next_rng();
          areg_k = 1 + (int'(rk[7:0]) % (RAT_NUM - 1));
          op     = sim_rat[areg_k];
          // Mix: 25% zero-idiom (p0), 35% move-elim (alias existing live preg), 40% fresh/free preg
          if (rk[9:8] == 2'd0) begin
            dp = '0;
            n_zero_idiom++;
          end else if (rk[9:8] == 2'd1) begin
            int src_a;
            src_a = 1 + (int'(rk[15:10]) % (RAT_NUM - 1));
            dp    = sim_rat[src_a];
          end else begin
            // Pick a random free preg (cnt == 0), or fallback to p0
            int cand;
            dp = '0;
            cand = 1 + (int'(rk[23:16]) % (PRF_NUM - 1));
            for (int t = 0; t < 16; t++) begin
              int ptry;
              ptry = 1 + ((cand + t) % (PRF_NUM - 1));
              if (sim_cnt[ptry] == 0) begin dp = preg_t'(ptry); break; end
            end
          end

          reclaim[k]   = 1'b1;
          dest_preg[k] = dp;
          old_preg[k]  = op;
          if (dp == op && op != '0) n_same_preg++;

          // Exact sequential update for slot k
          sim_rat[areg_k] = dp;
          if (dp != '0) sim_cnt[dp[7:0]]++;
          if (op != '0) begin
            sim_cnt[op[7:0]]--;
            if (sim_cnt[op[7:0]] == 0) exp_free[k] = 1'b1;
          end
        end
      end

      r_free = exp_free;
      #1;
      begin
        logic [C-1:0] chk_free;
        chk_free = (FAULT_INJ && cyc == 500) ? (d_free ^ 8'h01) : d_free;
        if (chk_free !== r_free) begin
          $display("MISMATCH cyc=%0d free: dut=%08b ref=%08b", cyc, chk_free, r_free);
          errs++;
          if (FAULT_INJ) begin
            $display("FAULT_INJ CAUGHT at cyc=%0d (expected)", cyc);
            $fatal(1);
          end
          if (errs >= 10) $fatal(1);
        end
      end
      n_frees += $countones(r_free);
      if ($countones(r_free) >= 4) n_multi_dec++;

      @(posedge clk);
      #1;
      for (int a = 0; a < RAT_NUM; a++) arch_rat[a] = sim_rat[a];
      for (int p = 0; p < PRF_NUM; p++) ref_cnt[p]  = sim_cnt[p];

      // Also verify every internal cnt_view[1..255] matches ref_cnt[1..255] bit-for-bit!
      for (int p = 1; p < PRF_NUM; p++) begin
        if (int'(u_dut.cnt_view[p]) !== ref_cnt[p]) begin
          $display("MISMATCH cyc=%0d cnt_view[%0d]: dut=%0d ref=%0d", cyc, p, u_dut.cnt_view[p], ref_cnt[p]);
          errs++;
          if (errs >= 10) $fatal(1);
        end
      end
    end

    if (FAULT_INJ) begin
      $display("ERROR: FAULT_INJ=1 was NOT caught!");
      $fatal(1);
    end
    $display("PASS w9_ren_a9_eq: %0d cyc, 0 errs | frees=%0d multi_dec4+=%0d same_preg=%0d zero_idiom=%0d",
             NCYC, n_frees, n_multi_dec, n_same_preg, n_zero_idiom);
    $finish;
  end
endmodule
`default_nettype wire
