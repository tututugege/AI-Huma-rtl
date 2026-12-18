`default_nettype none
// Standalone randomized RTL-vs-golden equivalence test for dcache_swb (Wave 3C W5A + W5B).
// Verifies pre-registered pick_oh_q / pick_any_q / preempt_want_c_q / full_preempt_c_q and
// pure-FF one-hot fs_evict_out 512b eviction byte merge over 50,000 randomized stress cycles.
module tb_swb_eq;
  import dcache_pkg::*;

  localparam int SWB_FREE_LIM = SWB_N - NST;
  localparam int NCYC = 50000;

  logic                  clk = 1'b0;
  logic                  rst_n = 1'b0;
  always #5 clk = ~clk;

  logic                  fill_occupies_bank;
  logic [WBANKS-1:0]     s1_rd_bank_busy;
  logic [NST-1:0]        s2_st_granted;
  logic [WBANKS-1:0]     preempt_mask;
  logic                  st_swb_full;
  logic                  fill_valid;
  logic [SET_W-1:0]      fw_set;
  logic [WAYS-1:0]       fill_clear_oh;
  logic                  syn_evict_swb_en;
  logic [SET_W-1:0]      syn_evict_swb_set;
  logic [1:0]            syn_evict_swb_way;
  logic [NST-1:0]        st_pw;
  logic [SET_W-1:0]      st_set      [NST];
  logic [1:0]            st_way      [NST];
  logic [LINE_BITS-1:0]  st_data     [NST];
  logic [LINE_BYTES-1:0] st_strb     [NST];
  logic [SET_W-1:0]      ld_set      [NLD];
  logic [WORD_W-1:0]     ld_word     [NLD];
  logic [DW-1:0]         ld_byp_data [NLD][WAYS];
  logic [SBW-1:0]        ld_byp_strb [NLD][WAYS];
  logic [SET_W-1:0]      fs_set;
  logic [1:0]            fs_victim;
  logic [LINE_BITS-1:0]  fs_evict_in;
  logic [LINE_BITS-1:0]  fs_evict_out;
  logic [WBANKS-1:0]     wr_en;
  logic [SET_W-1:0]      wr_set      [WBANKS];
  logic [1:0]            wr_way      [WBANKS];
  logic [DW-1:0]         wr_data     [WBANKS];
  logic [SBW-1:0]        wr_strb     [WBANKS];

  dcache_swb u_dut (.*);

  // ---- Independent behavioral golden reference ----
  logic [SWB_N-1:0]      g_valid;
  logic [SET_W-1:0]      g_set   [SWB_N];
  logic [1:0]            g_way   [SWB_N];
  logic [WBANKS-1:0]     g_bmask [SWB_N];
  logic [LINE_BITS-1:0]  g_data  [SWB_N];
  logic [LINE_BYTES-1:0] g_strb  [SWB_N];

  logic [WBANKS-1:0]     ref_preempt_mask;
  logic                  ref_st_swb_full;
  logic [DW-1:0]         ref_ld_byp_data [NLD][WAYS];
  logic [SBW-1:0]        ref_ld_byp_strb [NLD][WAYS];
  logic [LINE_BITS-1:0]  ref_fs_evict_out;
  logic [WBANKS-1:0]     ref_wr_en;
  logic [SET_W-1:0]      ref_wr_set  [WBANKS];
  logic [1:0]            ref_wr_way  [WBANKS];
  logic [DW-1:0]         ref_wr_data [WBANKS];
  logic [SBW-1:0]        ref_wr_strb [WBANKS];

  logic [63:0] rng = 64'h9e37_79b9_7f4a_7c15;
  function automatic logic [31:0] next_rand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  task automatic compute_golden_comb();
    int pick_idx [WBANKS];
    int used_q, used_after, st_cnt;
    logic pwant;
    used_q = 0;
    for (int k = 0; k < SWB_N; k++) if (g_valid[k]) used_q++;
    st_cnt = 0;
    for (int p = 0; p < NST; p++) if (s2_st_granted[p]) st_cnt++;
    pwant = (used_q + st_cnt) > SWB_FREE_LIM;

    for (int b = 0; b < WBANKS; b++) begin
      pick_idx[b] = -1;
      for (int k = 0; k < SWB_N; k++) begin
        if (pick_idx[b] == -1 && g_valid[k] && g_bmask[k][b]) pick_idx[b] = k;
      end
      ref_preempt_mask[b] = (!fill_occupies_bank && pwant && (pick_idx[b] != -1));
      ref_wr_en[b]        = !s1_rd_bank_busy[b] && (pick_idx[b] != -1);
      if (pick_idx[b] != -1) begin
        ref_wr_set[b]  = g_set[pick_idx[b]];
        ref_wr_way[b]  = g_way[pick_idx[b]];
        ref_wr_data[b] = g_data[pick_idx[b]][b * DW +: DW];
        ref_wr_strb[b] = g_strb[pick_idx[b]][b * SBW +: SBW];
      end else begin
        ref_wr_set[b]  = '0;
        ref_wr_way[b]  = '0;
        ref_wr_data[b] = '0;
        ref_wr_strb[b] = '0;
      end
    end

    used_after = 0;
    for (int k = 0; k < SWB_N; k++) begin
      logic [WBANKS-1:0] rm;
      rm = g_bmask[k];
      if (pwant) begin
        for (int b = 0; b < WBANKS; b++) if (pick_idx[b] == k) rm[b] = 1'b0;
      end
      if (g_valid[k] && (|rm)) used_after++;
    end
    ref_st_swb_full = fill_occupies_bank ? pwant : ((used_after + st_cnt) > SWB_FREE_LIM);

    for (int i = 0; i < NLD; i++) begin
      for (int w = 0; w < WAYS; w++) begin
        ref_ld_byp_data[i][w] = '0;
        ref_ld_byp_strb[i][w] = '0;
        for (int k = 0; k < SWB_N; k++) begin
          if (g_valid[k] && (g_set[k] == ld_set[i]) && (g_way[k] == 2'(w))) begin
            ref_ld_byp_data[i][w] = g_data[k][int'(ld_word[i]) * DW +: DW];
            ref_ld_byp_strb[i][w] = g_strb[k][int'(ld_word[i]) * SBW +: SBW];
          end
        end
      end
    end

    ref_fs_evict_out = fs_evict_in;
    for (int k = 0; k < SWB_N; k++) begin
      if (g_valid[k] && (g_set[k] == fs_set) && (g_way[k] == fs_victim)) begin
        for (int bi = 0; bi < LINE_BYTES; bi++) begin
          if (g_strb[k][bi]) ref_fs_evict_out[8 * bi +: 8] = g_data[k][8 * bi +: 8];
        end
      end
    end
  endtask

  task automatic step_golden_seq();
    int pick_idx [WBANKS];
    for (int b = 0; b < WBANKS; b++) begin
      pick_idx[b] = -1;
      for (int k = 0; k < SWB_N; k++) begin
        if (pick_idx[b] == -1 && g_valid[k] && g_bmask[k][b]) pick_idx[b] = k;
      end
      if (!s1_rd_bank_busy[b] && pick_idx[b] != -1) begin
        g_bmask[pick_idx[b]][b]              = 1'b0;
        g_strb[pick_idx[b]][b * SBW +: SBW]  = '0;
      end
    end
    for (int k = 0; k < SWB_N; k++) begin
      g_valid[k] = g_valid[k] && (|g_bmask[k]);
      if (fill_valid && g_valid[k] && (g_set[k] == fw_set) && fill_clear_oh[g_way[k]]) begin
        g_valid[k] = 1'b0; g_bmask[k] = '0; g_strb[k] = '0;
      end
      if (syn_evict_swb_en && g_valid[k] && (g_set[k] == syn_evict_swb_set) && (g_way[k] == syn_evict_swb_way)) begin
        g_valid[k] = 1'b0; g_bmask[k] = '0; g_strb[k] = '0;
      end
    end
    for (int p = 0; p < NST; p++) begin
      if (st_pw[p]) begin
        int slot;
        logic [WBANKS-1:0] pm;
        for (int b = 0; b < WBANKS; b++) pm[b] = |st_strb[p][b * SBW +: SBW];
        slot = -1;
        for (int k = 0; k < SWB_N; k++) begin
          if (g_valid[k] && g_set[k] == st_set[p] && g_way[k] == st_way[p]) slot = k;
        end
        if (slot == -1) begin
          for (int k = 0; k < SWB_N; k++) if (!g_valid[k] && slot == -1) slot = k;
          if (slot != -1) begin
            g_valid[slot] = 1'b1;
            g_set[slot]   = st_set[p];
            g_way[slot]   = st_way[p];
            g_bmask[slot] = '0;
            g_data[slot]  = '0;
            g_strb[slot]  = '0;
          end
        end
        if (slot != -1) begin
          g_bmask[slot] = g_bmask[slot] | pm;
          g_strb[slot]  = g_strb[slot]  | st_strb[p];
          for (int bi = 0; bi < LINE_BYTES; bi++) begin
            if (st_strb[p][bi]) g_data[slot][8 * bi +: 8] = st_data[p][8 * bi +: 8];
          end
        end
      end
    end
  endtask

  int cnt_preempt = 0, cnt_full = 0, cnt_ev_merge = 0, cnt_st_coal = 0, cnt_drain = 0;

  initial begin
    fill_occupies_bank = 1'b0;
    s1_rd_bank_busy    = '0;
    s2_st_granted      = '0;
    fill_valid         = 1'b0;
    fw_set             = '0;
    fill_clear_oh      = '0;
    syn_evict_swb_en   = 1'b0;
    syn_evict_swb_set  = '0;
    syn_evict_swb_way  = '0;
    st_pw              = '0;
    for (int p = 0; p < NST; p++) begin
      st_set[p] = '0; st_way[p] = '0; st_data[p] = '0; st_strb[p] = '0;
    end
    for (int i = 0; i < NLD; i++) begin
      ld_set[i] = '0; ld_word[i] = '0;
    end
    fs_set      = '0;
    fs_victim   = '0;
    fs_evict_in = '0;

    g_valid = '0;
    for (int k = 0; k < SWB_N; k++) begin
      g_set[k] = '0; g_way[k] = '0; g_bmask[k] = '0; g_data[k] = '0; g_strb[k] = '0;
    end

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      int cur_used;
      logic [31:0] r;
      @(negedge clk);
      r = next_rand();
      fill_occupies_bank = (r[3:0] < 4'd3);
      s2_st_granted      = NST'(r[7:4] < 4'd8);
      // Respect SWB preemption on s1_rd_bank_busy (realistic S1 contract)
      s1_rd_bank_busy    = fill_occupies_bank ? {WBANKS{1'b1}} : r[15:8];
      if (!fill_occupies_bank) begin
        // Wait for preempt_mask to settle after fill_occupies_bank/s2_st_granted
        #1;
        s1_rd_bank_busy = s1_rd_bank_busy & ~preempt_mask;
      end

      // Small set space (4 sets x 4 ways) to maximize coalescing, forwarding, eviction merge, and full pressure!
      fill_valid        = (next_rand() % 10 < 2);
      fw_set            = SET_W'(next_rand() % 4);
      fill_clear_oh     = WAYS'(next_rand() & 4'hF);
      syn_evict_swb_en  = !fill_valid && (next_rand() % 10 < 2);
      syn_evict_swb_set = SET_W'(next_rand() % 4);
      syn_evict_swb_way = 2'(next_rand() & 3);

      cur_used = 0;
      for (int k = 0; k < SWB_N; k++) if (g_valid[k]) cur_used++;

      for (int p = 0; p < NST; p++) begin
        logic [LINE_BYTES-1:0] sb;
        st_set[p] = SET_W'(next_rand() % 4);
        st_way[p] = 2'(next_rand() & 3);
        for (int w = 0; w < 16; w++) st_data[p][32*w +: 32] = next_rand();
        sb = {next_rand(), next_rand()} & {next_rand(), next_rand()};
        if (sb == '0) sb = 64'h1;
        st_strb[p] = sb;
        // Legal store enqueue: never overflow SWB (respects S1 st_swb_full contract)
        st_pw[p] = (cur_used < SWB_N) && (next_rand() % 10 < 7);
        if (st_pw[p]) begin
          for (int k = 0; k < SWB_N; k++) begin
            if (g_valid[k] && g_set[k] == st_set[p] && g_way[k] == st_way[p]) cnt_st_coal++;
          end
        end
      end

      for (int i = 0; i < NLD; i++) begin
        ld_set[i]  = SET_W'(next_rand() % 4);
        ld_word[i] = WORD_W'(next_rand() & 7);
      end
      fs_set    = SET_W'(next_rand() % 4);
      fs_victim = 2'(next_rand() & 3);
      for (int w = 0; w < 16; w++) fs_evict_in[32*w +: 32] = next_rand();

      #1;
      compute_golden_comb();

      if (preempt_mask !== ref_preempt_mask) begin
        $display("FAIL cyc=%0d preempt_mask got=%b ref=%b", cyc, preempt_mask, ref_preempt_mask);
        $fatal(1);
      end
      if (st_swb_full !== ref_st_swb_full) begin
        $display("FAIL cyc=%0d st_swb_full got=%b ref=%b", cyc, st_swb_full, ref_st_swb_full);
        $fatal(1);
      end
      if (wr_en !== ref_wr_en) begin
        $display("FAIL cyc=%0d wr_en got=%b ref=%b", cyc, wr_en, ref_wr_en);
        $fatal(1);
      end
      for (int b = 0; b < WBANKS; b++) begin
        if (wr_set[b] !== ref_wr_set[b] || wr_way[b] !== ref_wr_way[b] ||
            wr_data[b] !== ref_wr_data[b] || wr_strb[b] !== ref_wr_strb[b]) begin
          $display("FAIL cyc=%0d bank=%0d wr mismatch", cyc, b);
          $fatal(1);
        end
      end
      for (int i = 0; i < NLD; i++) begin
        for (int w = 0; w < WAYS; w++) begin
          if (ld_byp_data[i][w] !== ref_ld_byp_data[i][w] || ld_byp_strb[i][w] !== ref_ld_byp_strb[i][w]) begin
            $display("FAIL cyc=%0d ld=%0d way=%0d byp mismatch", cyc, i, w);
            $fatal(1);
          end
        end
      end
      if (fs_evict_out !== ref_fs_evict_out) begin
        $display("FAIL cyc=%0d fs_evict_out mismatch got=%h ref=%h", cyc, fs_evict_out, ref_fs_evict_out);
        $fatal(1);
      end

      if (|preempt_mask) cnt_preempt++;
      if (st_swb_full) cnt_full++;
      if (fs_evict_out !== fs_evict_in) cnt_ev_merge++;
      if (|wr_en) cnt_drain++;

      @(posedge clk);
      step_golden_seq();
    end

    $display("PASS tb_swb_eq: %0d cyc 0 mismatches (preempt=%0d full=%0d ev_merge=%0d coal=%0d drain=%0d)",
             NCYC, cnt_preempt, cnt_full, cnt_ev_merge, cnt_st_coal, cnt_drain);
    if (cnt_preempt < 100 || cnt_full < 100 || cnt_ev_merge < 100) begin
      $display("FAIL tb_swb_eq: insufficient stress coverage!");
      $fatal(1);
    end
    $finish;
  end
endmodule
`default_nettype wire
