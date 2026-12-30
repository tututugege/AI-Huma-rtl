`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage1 (SWB drain/preempt/coalesce)
// 4-entry (SWB_N=4) line-coalescing Load-priority Store Write-Coalescing Buffer (SWB) for the 8-bank word-interleaved
// TRUE 6T 1RW L1D data array (EXP-076).
// - Entries are keyed uniquely by (set_idx, way_idx) and hold an 8-bit dirty word-bank mask, 512-bit data,
//   and 64-bit byte enables.
// - Preemption and store backpressure are driven purely from registered state (swb_q + s2_st_granted) with
//   zero combinational path from Stage-2 tag compare into Stage-1 bank arbitration.
// - Every word bank b not occupied by fill or Stage-1 load/store/pf drains the lowest-index pending entry.
// - Provides byte-accurate forwarding to Stage-2 load hits (including ICache probes) and Stage-2 victim evictions.
module dcache_swb
  import dcache_pkg::*;
(
  input  logic                   clk,
  input  logic                   rst_n,
  // Stage-1 bank arbitration interface
  input  logic                   fill_occupies_bank,
  input  logic [WBANKS-1:0]      s1_rd_bank_busy,
  input  logic [NST-1:0]         s2_st_granted,
  output logic [WBANKS-1:0]      preempt_mask,
  output logic                   st_swb_full,
  // Stage-2 fill / synonym eviction invalidation
  input  logic                   fill_valid,
  input  logic [SET_W-1:0]       fw_set,
  input  logic [WAYS-1:0]        fill_clear_oh,
  input  logic                   syn_evict_swb_en,
  input  logic [SET_W-1:0]       syn_evict_swb_set,
  input  logic [1:0]             syn_evict_swb_way,
  // Stage-2 store hits to enqueue/coalesce (port order 0..NST-1, 64B line-write interface)
  input  logic [NST-1:0]         st_pw,
  input  logic [SET_W-1:0]       st_set      [NST],
  input  logic [1:0]             st_way      [NST],
  input  logic [LINE_BITS-1:0]   st_data     [NST],
  input  logic [LINE_BYTES-1:0]  st_strb     [NST],
  // Stage-2 load hit per-way byte-forwarding (100% pure-FF driven from registered swb_q, ld_set, ld_word)
  input  logic [SET_W-1:0]       ld_set      [NLD],
  input  logic [WORD_W-1:0]      ld_word     [NLD],
  output logic [DW-1:0]          ld_byp_data [NLD][WAYS],
  output logic [SBW-1:0]         ld_byp_strb [NLD][WAYS],
  // Stage-2 dirty victim eviction byte-merge (reads registered swb_q)
  input  logic [SET_W-1:0]       fs_set,
  input  logic [1:0]             fs_victim,
  input  logic [LINE_BITS-1:0]   fs_evict_in,
  output logic [LINE_BITS-1:0]   fs_evict_out,
  // 1RW Data SRAM drain write ports (one per word bank b=0..7)
  output logic [WBANKS-1:0]      wr_en,
  output logic [SET_W-1:0]       wr_set      [WBANKS],
  output logic [1:0]             wr_way      [WBANKS],
  output logic [DW-1:0]          wr_data     [WBANKS],
  output logic [SBW-1:0]         wr_strb     [WBANKS]
);

  localparam int SWB_FREE_LIM = SWB_N - NST;

  // ------------------------------------------------------------------ registered state
  logic [SWB_N-1:0]       valid_q;
  logic [SET_W-1:0]       set_q    [SWB_N];
  logic [1:0]             way_q    [SWB_N];
  logic [WAYS-1:0]        way_oh_q [SWB_N];
  logic [WBANKS-1:0]      bmask_q  [SWB_N];
  logic [LINE_BITS-1:0]   data_q   [SWB_N];
  logic [LINE_BYTES-1:0]  strb_q   [SWB_N];
  // Pre-registered per-bank drain pick & preemption/full flags (cuts swb <-> s1 ping-pong, 0-cycle)
  logic [SWB_N-1:0]       pick_oh_q        [WBANKS];
  logic [WBANKS-1:0]      pick_any_q;
  logic [NST:0]           preempt_want_c_q;
  logic [NST:0]           full_preempt_c_q;

  // ------------------------------------------------------------------ preemption & store backpressure (pure-FF!)
  logic [$clog2(NST + 1)-1:0] s2_st_cnt;
  logic                       preempt_want, preempt_active, st_swb_full_preempt;

  ttg_popcount #(.N(NST)) u_s2_st (.bits(s2_st_granted), .count(s2_st_cnt));

  assign preempt_want        = preempt_want_c_q[s2_st_cnt];
  assign st_swb_full_preempt = full_preempt_c_q[s2_st_cnt];
  assign preempt_active      = !fill_occupies_bank && preempt_want;
  assign preempt_mask        = preempt_active ? pick_any_q : '0;
  assign st_swb_full         = fill_occupies_bank ? preempt_want : st_swb_full_preempt;

  // ------------------------------------------------------------------ 1RW Data SRAM drain outputs
  // Decouple wr_set/wr_way/wr_data/wr_strb from s1_rd_bank_busy (driven directly from FF pick_oh_q).
  logic [SWB_N-1:0] drain_oh [WBANKS];
  for (genvar b = 0; b < WBANKS; b++) begin : g_drain
    logic [DW-1:0]  b_data [SWB_N];
    logic [SBW-1:0] b_strb [SWB_N];
    always_comb begin
      wr_en[b]    = !s1_rd_bank_busy[b] && pick_any_q[b];
      drain_oh[b] = wr_en[b] ? pick_oh_q[b] : '0;
      for (int k = 0; k < SWB_N; k++) begin
        b_data[k] = data_q[k][b * DW +: DW];
        b_strb[k] = strb_q[k][b * SBW +: SBW];
      end
    end
    ttg_onehot_mux #(.N(SWB_N), .W(SET_W)) u_wset  (.sel(pick_oh_q[b]), .data(set_q),  .out(wr_set[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(2))     u_wway  (.sel(pick_oh_q[b]), .data(way_q),  .out(wr_way[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(DW))    u_wdata (.sel(pick_oh_q[b]), .data(b_data), .out(wr_data[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(SBW))   u_wstrb (.sel(pick_oh_q[b]), .data(b_strb), .out(wr_strb[b]));
  end

  // ------------------------------------------------------------------ S2 Load hit per-way byte forwarding
  // 100% pure-FF driven: pre-select the 64-bit word and match (set_q, way_oh_q[k][w]) using S1-registered
  // ld_set/ld_word in parallel with Tag/Data SRAM reads (zero dependency on Tag compare!).
  // Entries are uniquely keyed by (set, way), so way_k_oh[w] is strictly one-hot.
  for (genvar i = 0; i < NLD; i++) begin : g_ld_byp
    logic [SWB_N-1:0] ld_set_hit;
    logic [DW-1:0]    ld_wdata [SWB_N];
    logic [SBW-1:0]   ld_wstrb [SWB_N];
    always_comb begin
      for (int k = 0; k < SWB_N; k++) begin
        ld_set_hit[k] = valid_q[k] && (set_q[k] == ld_set[i]);
        ld_wdata[k]   = '0;
        ld_wstrb[k]   = '0;
        for (int w = 0; w < DWORDS; w++) begin
          if (ld_word[i] == WORD_W'(w)) begin
            ld_wdata[k] = data_q[k][w * DW +: DW];
            ld_wstrb[k] = strb_q[k][w * SBW +: SBW];
          end
        end
      end
    end
    for (genvar w = 0; w < WAYS; w++) begin : g_way_byp
      logic [SWB_N-1:0] way_k_oh;
      always_comb begin
        for (int k = 0; k < SWB_N; k++) way_k_oh[k] = ld_set_hit[k] && way_oh_q[k][w];
      end
      ttg_onehot_mux #(.N(SWB_N), .W(DW))  u_byp_d (.sel(way_k_oh), .data(ld_wdata), .out(ld_byp_data[i][w]));
      ttg_onehot_mux #(.N(SWB_N), .W(SBW)) u_byp_s (.sel(way_k_oh), .data(ld_wstrb), .out(ld_byp_strb[i][w]));
    end
  end

  // ------------------------------------------------------------------ S2 Victim eviction byte merge
  // Pure-FF driven fs_set/fs_victim -> one-hot SWB select in parallel with Data SRAM read -> single 2:1 byte mux.
  logic [SWB_N-1:0]      ev_hit_oh;
  logic [LINE_BITS-1:0]  ev_swb_data;
  logic [LINE_BYTES-1:0] ev_swb_strb;
  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      ev_hit_oh[k] = valid_q[k] && (set_q[k] == fs_set) && (way_q[k] == fs_victim);
    end
  end
  ttg_onehot_mux #(.N(SWB_N), .W(LINE_BITS))  u_ev_d (.sel(ev_hit_oh), .data(data_q), .out(ev_swb_data));
  ttg_onehot_mux #(.N(SWB_N), .W(LINE_BYTES)) u_ev_s (.sel(ev_hit_oh), .data(strb_q), .out(ev_swb_strb));
  always_comb begin
    for (int bi = 0; bi < LINE_BYTES; bi++) begin
      fs_evict_out[8 * bi +: 8] = ev_swb_strb[bi] ? ev_swb_data[8 * bi +: 8] : fs_evict_in[8 * bi +: 8];
    end
  end

  // ------------------------------------------------------------------ next-state computation
  // Step A: clear drained word banks; Step B: invalidate evicted/filled line -> *_ab baseline.
  // Step C (Wave 1c, 0-cycle): parallel 3-port CAM on valid_ab + 3 pairwise port comparisons +
  // ttg_pick_k(8, 3) free-slot alloc + parallel 3-port 512b expansion + single-level 4-way byte merge.
  logic [SWB_N-1:0]      valid_ab, valid_d;
  logic [SET_W-1:0]      set_ab   [SWB_N];
  logic [1:0]            way_ab   [SWB_N];
  logic [WBANKS-1:0]     bmask_ab [SWB_N];
  logic [LINE_BITS-1:0]  data_ab  [SWB_N];
  logic [LINE_BYTES-1:0] strb_ab  [SWB_N];

  logic [SET_W-1:0]      set_d   [SWB_N];
  logic [1:0]            way_d   [SWB_N];
  logic [WBANKS-1:0]     bmask_d [SWB_N];
  logic [LINE_BITS-1:0]  data_d  [SWB_N];
  logic [LINE_BYTES-1:0] strb_d  [SWB_N];

  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      logic [WBANKS-1:0]     nm;
      logic [LINE_BYTES-1:0] ns;
      nm = bmask_q[k];
      ns = strb_q[k];
      for (int b = 0; b < WBANKS; b++) begin
        if (drain_oh[b][k]) begin
          nm[b]              = 1'b0;
          ns[b * SBW +: SBW] = '0;
        end
      end
      valid_ab[k] = valid_q[k] && (|nm);
      set_ab[k]   = set_q[k];
      way_ab[k]   = way_q[k];
      bmask_ab[k] = nm;
      data_ab[k]  = data_q[k];
      strb_ab[k]  = ns;
      if (fill_valid && valid_ab[k] && (set_ab[k] == fw_set) && (|(way_oh_q[k] & fill_clear_oh))) begin
        valid_ab[k] = 1'b0;
        bmask_ab[k] = '0;
        strb_ab[k]  = '0;
      end
      if (syn_evict_swb_en && valid_ab[k] && (set_ab[k] == syn_evict_swb_set) &&
          (way_ab[k] == syn_evict_swb_way)) begin
        valid_ab[k] = 1'b0;
        bmask_ab[k] = '0;
        strb_ab[k]  = '0;
      end
    end
  end

  // Parallel per-port CAM on valid_ab (entries are uniquely keyed by (set, way) -> strictly one-hot,
  // no ttg_first_set needed; pre-match early set_ab == st_set in parallel with Tag SRAM)
  logic [SWB_N-1:0] hit_ab_oh  [NST];
  logic [NST-1:0]   hit_ab_any;

  for (genvar p = 0; p < NST; p++) begin : g_st_cam
    logic [SWB_N-1:0] set_ab_hit;
    always_comb begin
      for (int k = 0; k < SWB_N; k++) begin
        set_ab_hit[k]   = valid_ab[k] && (set_ab[k] == st_set[p]);
        hit_ab_oh[p][k] = st_pw[p] && set_ab_hit[k] && (way_ab[k] == st_way[p]);
      end
      hit_ab_any[p] = |hit_ab_oh[p];
    end
  end

  // Parallel free-slot picker for up to NST new lines
  logic [SWB_N-1:0] free_oh [NST];
  logic [NST-1:0]   free_v;
  ttg_pick_k #(.N(SWB_N), .K(NST)) u_free_pick (
    .req     (~valid_ab),
    .pick_oh (free_oh),
    .valid   (free_v)
  );

  // Target one-hot assignment & 64B line merge (parameterized over NST; single 2:1 mux when NST == 1)
  logic [SWB_N-1:0] tgt_oh [NST];
  logic [WBANKS-1:0] p_bmask [NST];
`ifndef SYNTHESIS
  logic [NST-1:0]   ovf_dbg;
`endif

  always_comb begin
    logic [NST-1:0]   na_v;
    logic [SWB_N-1:0] tg_v [NST];
    na_v = '0;
`ifndef SYNTHESIS
    ovf_dbg = '0;
`endif
    for (int p = 0; p < NST; p++) begin
      tg_v[p] = '0;
      for (int w = 0; w < WBANKS; w++) begin
        p_bmask[p][w] = |st_strb[p][w * SBW +: SBW];
      end
    end
    for (int p = 0; p < NST; p++) begin
      logic dup_earlier;
      logic [SWB_N-1:0] dup_tgt;
      int rank_p;
      dup_earlier = 1'b0;
      dup_tgt     = '0;
      rank_p      = 0;
      for (int q = 0; q < p; q++) begin
        if (st_pw[q] && (st_set[q] == st_set[p]) && (st_way[q] == st_way[p])) begin
          dup_earlier = 1'b1;
          dup_tgt     = tg_v[q];
        end
        if (na_v[q]) rank_p = rank_p + 1;
      end
      na_v[p] = st_pw[p] && !hit_ab_any[p] && !dup_earlier;
`ifndef SYNTHESIS
      ovf_dbg[p] = na_v[p] && !free_v[rank_p];
`endif
      if (hit_ab_any[p])    tg_v[p] = hit_ab_oh[p];
      else if (dup_earlier) tg_v[p] = dup_tgt;
      else if (na_v[p])     tg_v[p] = free_v[rank_p] ? free_oh[rank_p] : '0;
      else                  tg_v[p] = '0;
    end
    for (int p = 0; p < NST; p++) tgt_oh[p] = tg_v[p];
  end

  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      logic                  any_m, is_new;
      logic [WBANKS-1:0]     base_bm;
      logic [LINE_BITS-1:0]  base_d;
      logic [LINE_BYTES-1:0] base_s;

      any_m = 1'b0;
      for (int p = 0; p < NST; p++) any_m = any_m | tgt_oh[p][k];
      is_new = !valid_ab[k] && any_m;

      valid_d[k] = valid_ab[k] | any_m;
      set_d[k]   = set_ab[k];
      way_d[k]   = way_ab[k];
      if (is_new) begin
        for (int p = NST - 1; p >= 0; p--) begin
          if (tgt_oh[p][k]) begin
            set_d[k] = st_set[p];
            way_d[k] = st_way[p];
          end
        end
      end

      base_bm = valid_ab[k] ? bmask_ab[k] : '0;
      base_d  = valid_ab[k] ? data_ab[k]  : '0;
      base_s  = valid_ab[k] ? strb_ab[k]  : '0;

      bmask_d[k] = base_bm;
      for (int p = 0; p < NST; p++) begin
        if (tgt_oh[p][k]) bmask_d[k] = bmask_d[k] | p_bmask[p];
      end

      strb_d[k] = base_s;
      data_d[k] = base_d;
      for (int p = 0; p < NST; p++) begin
        if (tgt_oh[p][k]) begin
          strb_d[k] = strb_d[k] | st_strb[p];
          for (int bi = 0; bi < LINE_BYTES; bi++) begin
            if (st_strb[p][bi]) data_d[k][8 * bi +: 8] = st_data[p][8 * bi +: 8];
          end
        end
      end
    end
  end

  // ------------------------------------------------------------------ precompute next-cycle pick & full flags
  logic [SWB_N-1:0]      pick_req_d       [WBANKS];
  logic [SWB_N-1:0]      pick_oh_d        [WBANKS];
  logic [WBANKS-1:0]     pick_any_d;
  logic [SWB_N-1:0]      rem_valid_d;
  logic [SWB_CNT_W-1:0]  used_d_cnt, used_after_d_cnt;
  logic [NST:0]          preempt_want_c_d, full_preempt_c_d;

  for (genvar b = 0; b < WBANKS; b++) begin : g_pick_d
    always_comb begin
      for (int k = 0; k < SWB_N; k++) pick_req_d[b][k] = valid_d[k] && bmask_d[k][b];
    end
    ttg_first_set #(.N(SWB_N)) u_pick_d (.req(pick_req_d[b]), .onehot(pick_oh_d[b]), .any(pick_any_d[b]));
  end

  always_comb begin
    rem_valid_d[0] = 1'b0;
    for (int k = 1; k < SWB_N; k++) begin
      logic [WBANKS-1:0] rem_m_d;
      for (int b = 0; b < WBANKS; b++) begin
        logic earlier_b;
        earlier_b = 1'b0;
        for (int j = 0; j < k; j++) earlier_b = earlier_b | pick_req_d[b][j];
        rem_m_d[b] = pick_req_d[b][k] && earlier_b;
      end
      rem_valid_d[k] = |rem_m_d;
    end
  end

  ttg_popcount #(.N(SWB_N)) u_used_d       (.bits(valid_d),     .count(used_d_cnt));
  ttg_popcount #(.N(SWB_N)) u_used_after_d (.bits(rem_valid_d), .count(used_after_d_cnt));

  always_comb begin
    for (int c = 0; c <= NST; c++) begin
      preempt_want_c_d[c] = ({1'b0, used_d_cnt}       + (SWB_CNT_W + 1)'(c)) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
      full_preempt_c_d[c] = ({1'b0, used_after_d_cnt} + (SWB_CNT_W + 1)'(c)) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q    <= '0;
      pick_any_q <= '0;
      for (int b = 0; b < WBANKS; b++) pick_oh_q[b] <= '0;
      for (int c = 0; c <= NST; c++) begin
        preempt_want_c_q[c] <= ((SWB_CNT_W + 1)'(c) > (SWB_CNT_W + 1)'(SWB_FREE_LIM));
        full_preempt_c_q[c] <= ((SWB_CNT_W + 1)'(c) > (SWB_CNT_W + 1)'(SWB_FREE_LIM));
      end
      for (int k = 0; k < SWB_N; k++) begin
        bmask_q[k] <= '0;
        strb_q[k]  <= '0;
      end
    end else begin
      valid_q          <= valid_d;
      pick_any_q       <= pick_any_d;
      preempt_want_c_q <= preempt_want_c_d;
      full_preempt_c_q <= full_preempt_c_d;
      for (int b = 0; b < WBANKS; b++) pick_oh_q[b] <= pick_oh_d[b];
      for (int k = 0; k < SWB_N; k++) begin
        set_q[k]    <= set_d[k];
        way_q[k]    <= way_d[k];
        way_oh_q[k] <= WAYS'(1) << way_d[k];
        bmask_q[k]  <= bmask_d[k];
        data_q[k]   <= data_d[k];
        strb_q[k]   <= strb_d[k];
      end
    end
  end

`ifndef SYNTHESIS
  // Verify pre-registered pick_oh_q / pick_any_q / preempt_want / st_swb_full_preempt match direct recomputation
  logic [SWB_N-1:0]      chk_pick_oh [WBANKS];
  logic [WBANKS-1:0]     chk_pick_any;
  logic [SWB_N-1:0]      chk_rem_valid;
  logic [SWB_CNT_W-1:0]  chk_used_cnt, chk_used_after;
  logic                  chk_preempt_want, chk_full_preempt;
  always_comb begin
    chk_used_cnt = '0;
    for (int k = 0; k < SWB_N; k++) chk_used_cnt = chk_used_cnt + SWB_CNT_W'(valid_q[k]);
    chk_preempt_want = ({1'b0, chk_used_cnt} + (SWB_CNT_W + 1)'(s2_st_cnt)) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
    for (int b = 0; b < WBANKS; b++) begin
      chk_pick_oh[b]  = '0;
      chk_pick_any[b] = 1'b0;
      for (int k = 0; k < SWB_N; k++) begin
        if (!chk_pick_any[b] && valid_q[k] && bmask_q[k][b]) begin
          chk_pick_oh[b][k] = 1'b1;
          chk_pick_any[b]   = 1'b1;
        end
      end
    end
    chk_used_after = '0;
    for (int k = 0; k < SWB_N; k++) begin
      logic [WBANKS-1:0] rm;
      rm = bmask_q[k];
      if (chk_preempt_want) begin
        for (int b = 0; b < WBANKS; b++) if (chk_pick_oh[b][k]) rm[b] = 1'b0;
      end
      chk_rem_valid[k] = valid_q[k] && (|rm);
      chk_used_after   = chk_used_after + SWB_CNT_W'(chk_rem_valid[k]);
    end
    chk_full_preempt = ({1'b0, chk_used_after} + (SWB_CNT_W + 1)'(s2_st_cnt)) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
  end
  assert property (@(posedge clk) disable iff (!rst_n) (ovf_dbg == '0));
  assert property (@(posedge clk) disable iff (!rst_n) (pick_any_q == chk_pick_any));
  assert property (@(posedge clk) disable iff (!rst_n) (preempt_want == chk_preempt_want));
  assert property (@(posedge clk) disable iff (!rst_n) (st_swb_full_preempt == chk_full_preempt));
  for (genvar b = 0; b < WBANKS; b++) begin : g_sva_pick
    assert property (@(posedge clk) disable iff (!rst_n) (pick_oh_q[b] == chk_pick_oh[b]));
  end
  always_ff @(posedge clk) begin
    if (rst_n) begin
      for (int i = 0; i < SWB_N; i++) begin
        for (int j = i + 1; j < SWB_N; j++) begin
          if (valid_q[i] && valid_q[j] && (set_q[i] == set_q[j]) && (way_q[i] == way_q[j]))
            $error("dcache_swb: duplicate (set, way) key at slots %0d and %0d", i, j);
        end
      end
    end
  end
`endif

endmodule
`default_nettype wire
