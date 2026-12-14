`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage1 (SWB drain/preempt/coalesce)
// 8-entry line-coalescing Load-priority Store Write-Coalescing Buffer (SWB) for the 8-bank word-interleaved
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
  // Stage-2 store hits to enqueue/coalesce (port order 0..NST-1)
  input  logic [NST-1:0]         st_pw,
  input  logic [SET_W-1:0]       st_set      [NST],
  input  logic [1:0]             st_way      [NST],
  input  logic [WORD_W-1:0]      st_word     [NST],
  input  logic [DW-1:0]          st_data     [NST],
  input  logic [SBW-1:0]         st_strb     [NST],
  input  st2_t                   st_l2       [NST],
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

  localparam int LINE_BYTES = LINE_BITS / 8;
  localparam int SWB_FREE_LIM = SWB_N - NST;

  // ------------------------------------------------------------------ registered state
  logic [SWB_N-1:0]       valid_q;
  logic [SET_W-1:0]       set_q    [SWB_N];
  logic [1:0]             way_q    [SWB_N];
  logic [WAYS-1:0]        way_oh_q [SWB_N];
  logic [WBANKS-1:0]      bmask_q  [SWB_N];
  logic [LINE_BITS-1:0]   data_q   [SWB_N];
  logic [LINE_BYTES-1:0]  strb_q   [SWB_N];

  // ------------------------------------------------------------------ per-bank priority pick from swb_q
  logic [SWB_N-1:0] pick_req [WBANKS];
  logic [SWB_N-1:0] pick_oh  [WBANKS];
  logic [WBANKS-1:0] pick_any;

  for (genvar b = 0; b < WBANKS; b++) begin : g_pick
    always_comb begin
      for (int k = 0; k < SWB_N; k++) pick_req[b][k] = valid_q[k] && bmask_q[k][b];
    end
    ttg_first_set #(.N(SWB_N)) u_pick (.req(pick_req[b]), .onehot(pick_oh[b]), .any(pick_any[b]));
  end

  // ------------------------------------------------------------------ preemption & store backpressure
  // Precompute both fill_occupies_bank=0 (preempt_want) and fill_occupies_bank=1 (no preempt) branches
  // purely from registered swb_q, leaving only a single 2:1 mux on fill_occupies_bank (0-cycle change).
  logic [SWB_CNT_W-1:0] used_q_cnt, used_after_cnt;
  logic [$clog2(NST + 1)-1:0] s2_st_cnt;
  logic                 preempt_want, preempt_active, st_swb_full_preempt;
  logic [SWB_N-1:0]     rem_valid;

  ttg_popcount #(.N(SWB_N)) u_used_q (.bits(valid_q), .count(used_q_cnt));
  ttg_popcount #(.N(NST))   u_s2_st  (.bits(s2_st_granted), .count(s2_st_cnt));

  assign preempt_want   = ({1'b0, used_q_cnt} + {2'b0, s2_st_cnt}) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
  assign preempt_active = !fill_occupies_bank && preempt_want;
  assign preempt_mask   = preempt_active ? pick_any : '0;

  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      logic [WBANKS-1:0] rem_m;
      rem_m = bmask_q[k];
      if (preempt_want) begin
        for (int b = 0; b < WBANKS; b++) begin
          if (pick_oh[b][k]) rem_m[b] = 1'b0;
        end
      end
      rem_valid[k] = valid_q[k] && (|rem_m);
    end
  end

  ttg_popcount #(.N(SWB_N)) u_used_after (.bits(rem_valid), .count(used_after_cnt));
  assign st_swb_full_preempt = ({1'b0, used_after_cnt} + {2'b0, s2_st_cnt}) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);
  assign st_swb_full         = fill_occupies_bank ? preempt_want : st_swb_full_preempt;

  // ------------------------------------------------------------------ 1RW Data SRAM drain outputs
  // Decouple wr_set/wr_way/wr_data/wr_strb from s1_rd_bank_busy (driven directly from FF pick_oh).
  logic [SWB_N-1:0] drain_oh [WBANKS];
  for (genvar b = 0; b < WBANKS; b++) begin : g_drain
    logic [DW-1:0]  b_data [SWB_N];
    logic [SBW-1:0] b_strb [SWB_N];
    always_comb begin
      wr_en[b]    = !s1_rd_bank_busy[b] && pick_any[b];
      drain_oh[b] = wr_en[b] ? pick_oh[b] : '0;
      for (int k = 0; k < SWB_N; k++) begin
        b_data[k] = data_q[k][b * DW +: DW];
        b_strb[k] = strb_q[k][b * SBW +: SBW];
      end
    end
    ttg_onehot_mux #(.N(SWB_N), .W(SET_W)) u_wset  (.sel(pick_oh[b]), .data(set_q),  .out(wr_set[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(2))     u_wway  (.sel(pick_oh[b]), .data(way_q),  .out(wr_way[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(DW))    u_wdata (.sel(pick_oh[b]), .data(b_data), .out(wr_data[b]));
    ttg_onehot_mux #(.N(SWB_N), .W(SBW))   u_wstrb (.sel(pick_oh[b]), .data(b_strb), .out(wr_strb[b]));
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
  always_comb begin
    fs_evict_out = fs_evict_in;
    for (int k = 0; k < SWB_N; k++) begin
      if (valid_q[k] && (set_q[k] == fs_set) && (way_q[k] == fs_victim)) begin
        for (int bi = 0; bi < LINE_BYTES; bi++) begin
          if (strb_q[k][bi]) fs_evict_out[8 * bi +: 8] = data_q[k][8 * bi +: 8];
        end
      end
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

  // Pairwise port comparisons & target one-hot assignment (NST == 3)
  logic             same_01, same_02, same_12;
  logic [NST-1:0]   need_alloc;
  logic [SWB_N-1:0] alloc_oh [NST];
  logic [SWB_N-1:0] tgt_oh   [NST];

  always_comb begin
    same_01 = st_pw[0] && st_pw[1] && (st_set[0] == st_set[1]) && (st_way[0] == st_way[1]);
    same_02 = st_pw[0] && st_pw[2] && (st_set[0] == st_set[2]) && (st_way[0] == st_way[2]);
    same_12 = st_pw[1] && st_pw[2] && (st_set[1] == st_set[2]) && (st_way[1] == st_way[2]);

    need_alloc[0] = st_pw[0] && !hit_ab_any[0];
    need_alloc[1] = st_pw[1] && !hit_ab_any[1] && !same_01;
    need_alloc[2] = st_pw[2] && !hit_ab_any[2] && !same_02 && !same_12;

    alloc_oh[0] = free_v[0] ? free_oh[0] : '0;
    alloc_oh[1] = need_alloc[0] ? (free_v[1] ? free_oh[1] : '0)
                                : (free_v[0] ? free_oh[0] : '0);

    if (need_alloc[0] && need_alloc[1]) begin
      alloc_oh[2] = free_v[2] ? free_oh[2] : '0;
    end else if (need_alloc[0] || need_alloc[1]) begin
      alloc_oh[2] = free_v[1] ? free_oh[1] : '0;
    end else begin
      alloc_oh[2] = free_v[0] ? free_oh[0] : '0;
    end

    tgt_oh[0] = hit_ab_any[0] ? hit_ab_oh[0] : (need_alloc[0] ? alloc_oh[0] : '0);
    tgt_oh[1] = hit_ab_any[1] ? hit_ab_oh[1]
              : (same_01 ? alloc_oh[0] : (need_alloc[1] ? alloc_oh[1] : '0));
    tgt_oh[2] = hit_ab_any[2] ? hit_ab_oh[2]
              : (same_02 ? alloc_oh[0] : (same_12 ? alloc_oh[1] : (need_alloc[2] ? alloc_oh[2] : '0)));
  end

  // Parallel per-port 512b expansion from S1-registered word/data/strb (no 512b barrel shift:
  // p_data is only consumed where p_strb is 1, so each word replicates st_data with a 2:1 mux for st_l2)
  logic [WBANKS-1:0]     p_bmask [NST];
  logic [LINE_BITS-1:0]  p_data  [NST];
  logic [LINE_BYTES-1:0] p_strb  [NST];

  always_comb begin
    for (int p = 0; p < NST; p++) begin
      logic              l2_v;
      logic [WBANKS-1:0] w0_oh, w1_oh;
      l2_v       = |st_l2[p].strb;
      w0_oh      = WBANKS'(1) << st_word[p];
      w1_oh      = l2_v ? (WBANKS'(1) << st_l2[p].word) : '0;
      p_bmask[p] = w0_oh | w1_oh;
      for (int w = 0; w < WBANKS; w++) begin
        p_strb[p][w * SBW +: SBW] = (w0_oh[w] ? st_strb[p] : '0) | (w1_oh[w] ? st_l2[p].strb : '0);
        for (int b = 0; b < SBW; b++) begin
          p_data[p][(w * SBW + b) * 8 +: 8] = (w1_oh[w] && st_l2[p].strb[b])
                                            ? st_l2[p].data[8 * b +: 8]
                                            : st_data[p][8 * b +: 8];
        end
      end
    end
  end

  // Single-level 4-way priority merge per SWB slot (p=2 > p=1 > p=0 > base)
`ifndef SYNTHESIS
  logic [NST-1:0] ovf_dbg;
  always_comb begin
    ovf_dbg[0] = need_alloc[0] && !free_v[0];
    ovf_dbg[1] = need_alloc[1] && !(need_alloc[0] ? free_v[1] : free_v[0]);
    ovf_dbg[2] = need_alloc[2] && !((need_alloc[0] && need_alloc[1]) ? free_v[2]
                                   : ((need_alloc[0] || need_alloc[1]) ? free_v[1] : free_v[0]));
  end
`endif

  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      logic                  m0, m1, m2, any_m, is_new;
      logic [WBANKS-1:0]     base_bm;
      logic [LINE_BITS-1:0]  base_d;
      logic [LINE_BYTES-1:0] base_s;

      m0     = tgt_oh[0][k];
      m1     = tgt_oh[1][k];
      m2     = tgt_oh[2][k];
      any_m  = m0 | m1 | m2;
      is_new = !valid_ab[k] && any_m;

      valid_d[k] = valid_ab[k] | any_m;
      if (is_new) begin
        set_d[k] = m0 ? st_set[0] : (m1 ? st_set[1] : st_set[2]);
        way_d[k] = m0 ? st_way[0] : (m1 ? st_way[1] : st_way[2]);
      end else begin
        set_d[k] = set_ab[k];
        way_d[k] = way_ab[k];
      end

      base_bm = valid_ab[k] ? bmask_ab[k] : '0;
      base_d  = valid_ab[k] ? data_ab[k]  : '0;
      base_s  = valid_ab[k] ? strb_ab[k]  : '0;

      bmask_d[k] = base_bm
                 | (m0 ? p_bmask[0] : '0)
                 | (m1 ? p_bmask[1] : '0)
                 | (m2 ? p_bmask[2] : '0);

      for (int bi = 0; bi < LINE_BYTES; bi++) begin
        logic w0, w1, w2;
        w0 = m0 && p_strb[0][bi];
        w1 = m1 && p_strb[1][bi];
        w2 = m2 && p_strb[2][bi];
        strb_d[k][bi] = base_s[bi] | w0 | w1 | w2;
        if (w2)      data_d[k][8 * bi +: 8] = p_data[2][8 * bi +: 8];
        else if (w1) data_d[k][8 * bi +: 8] = p_data[1][8 * bi +: 8];
        else if (w0) data_d[k][8 * bi +: 8] = p_data[0][8 * bi +: 8];
        else         data_d[k][8 * bi +: 8] = base_d[8 * bi +: 8];
      end
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q <= '0;
      for (int k = 0; k < SWB_N; k++) begin
        bmask_q[k] <= '0;
        strb_q[k]  <= '0;
      end
    end else begin
      valid_q <= valid_d;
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
  assert property (@(posedge clk) disable iff (!rst_n) (ovf_dbg == '0));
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
