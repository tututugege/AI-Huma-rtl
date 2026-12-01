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
  // Stage-2 fill eviction / invalidation
  input  logic                   fill_valid,
  input  logic [SET_W-1:0]       fw_set,
  input  logic [1:0]             fill_victim,
  input  logic [1:0]             fill_way_tgt,
  // Stage-2 store hits to enqueue/coalesce (port order 0..NST-1)
  input  logic [NST-1:0]         st_pw,
  input  logic [SET_W-1:0]       st_set      [NST],
  input  logic [1:0]             st_way      [NST],
  input  logic [WORD_W-1:0]      st_word     [NST],
  input  logic [DW-1:0]          st_data     [NST],
  input  logic [SBW-1:0]         st_strb     [NST],
  input  st2_t                   st_l2       [NST],
  // Stage-2 load hit byte-forwarding (reads registered swb_q)
  input  logic [SET_W-1:0]       ld_set      [NLD],
  input  logic [1:0]             ld_way      [NLD],
  input  logic [WORD_W-1:0]      ld_word     [NLD],
  output logic [DW-1:0]          ld_byp_data [NLD],
  output logic [SBW-1:0]         ld_byp_strb [NLD],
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
  logic [SET_W-1:0]       set_q   [SWB_N];
  logic [1:0]             way_q   [SWB_N];
  logic [WBANKS-1:0]      bmask_q [SWB_N];
  logic [LINE_BITS-1:0]   data_q  [SWB_N];
  logic [LINE_BYTES-1:0]  strb_q  [SWB_N];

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
  logic [SWB_CNT_W-1:0] used_q_cnt, used_after_cnt;
  logic [$clog2(NST + 1)-1:0] s2_st_cnt;
  logic                 preempt_active;
  logic [SWB_N-1:0]     rem_valid;

  ttg_popcount #(.N(SWB_N)) u_used_q (.bits(valid_q), .count(used_q_cnt));
  ttg_popcount #(.N(NST))   u_s2_st  (.bits(s2_st_granted), .count(s2_st_cnt));

  assign preempt_active = !fill_occupies_bank &&
                          (({1'b0, used_q_cnt} + {2'b0, s2_st_cnt}) > (SWB_CNT_W + 1)'(SWB_FREE_LIM));
  assign preempt_mask   = preempt_active ? pick_any : '0;

  always_comb begin
    for (int k = 0; k < SWB_N; k++) begin
      logic [WBANKS-1:0] rem_m;
      rem_m = bmask_q[k];
      if (preempt_active) begin
        for (int b = 0; b < WBANKS; b++) begin
          if (pick_oh[b][k]) rem_m[b] = 1'b0;
        end
      end
      rem_valid[k] = valid_q[k] && (|rem_m);
    end
  end

  ttg_popcount #(.N(SWB_N)) u_used_after (.bits(rem_valid), .count(used_after_cnt));
  assign st_swb_full = ({1'b0, used_after_cnt} + {2'b0, s2_st_cnt}) > (SWB_CNT_W + 1)'(SWB_FREE_LIM);

  // ------------------------------------------------------------------ 1RW Data SRAM drain outputs
  logic [SWB_N-1:0] drain_oh [WBANKS];
  always_comb begin
    for (int b = 0; b < WBANKS; b++) begin
      wr_en[b]    = !s1_rd_bank_busy[b] && pick_any[b];
      drain_oh[b] = wr_en[b] ? pick_oh[b] : '0;
      wr_set[b]   = '0;
      wr_way[b]   = '0;
      wr_data[b]  = '0;
      wr_strb[b]  = '0;
      for (int k = 0; k < SWB_N; k++) begin
        if (drain_oh[b][k]) begin
          wr_set[b]  = set_q[k];
          wr_way[b]  = way_q[k];
          wr_data[b] = data_q[k][b * DW +: DW];
          wr_strb[b] = strb_q[k][b * SBW +: SBW];
        end
      end
    end
  end

  // ------------------------------------------------------------------ S2 Load hit byte forwarding
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      ld_byp_data[i] = '0;
      ld_byp_strb[i] = '0;
      for (int k = 0; k < SWB_N; k++) begin
        if (valid_q[k] && (set_q[k] == ld_set[i]) && (way_q[k] == ld_way[i])) begin
          ld_byp_data[i] = data_q[k][32'(ld_word[i]) * DW +: DW];
          ld_byp_strb[i] = strb_q[k][32'(ld_word[i]) * SBW +: SBW];
        end
      end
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
  // Step A: clear drained word banks; Step B: invalidate evicted/filled line; Step C: enqueue/coalesce S2 stores.
  logic [SWB_N-1:0]      valid_d;
  logic [SET_W-1:0]      set_d   [SWB_N];
  logic [1:0]            way_d   [SWB_N];
  logic [WBANKS-1:0]     bmask_d [SWB_N];
  logic [LINE_BITS-1:0]  data_d  [SWB_N];
  logic [LINE_BYTES-1:0] strb_d  [SWB_N];
`ifndef SYNTHESIS
  logic [NST-1:0]        ovf_dbg;
`endif

  always_comb begin
    // Step A + Step B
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
      valid_d[k] = valid_q[k] && (|nm);
      set_d[k]   = set_q[k];
      way_d[k]   = way_q[k];
      bmask_d[k] = nm;
      data_d[k]  = data_q[k];
      strb_d[k]  = ns;
      if (fill_valid && valid_d[k] && (set_d[k] == fw_set) &&
          ((way_d[k] == fill_victim) || (way_d[k] == fill_way_tgt))) begin
        valid_d[k] = 1'b0;
        bmask_d[k] = '0;
        strb_d[k]  = '0;
      end
    end

    // Step C: enqueue / coalesce S2 store hits in port order 0..NST-1
`ifndef SYNTHESIS
    ovf_dbg = '0;
`endif
    for (int p = 0; p < NST; p++) begin
      logic                     hit_e, has_free, l2_v;
      logic [$clog2(SWB_N)-1:0] hit_idx, free_idx, tgt_idx;
      logic [WBANKS-1:0]        wmask;
      l2_v     = |st_l2[p].strb;
      wmask    = (WBANKS'(1) << st_word[p]) | (l2_v ? (WBANKS'(1) << st_l2[p].word) : '0);
      hit_e    = 1'b0;
      hit_idx  = '0;
      has_free = 1'b0;
      free_idx = '0;
      tgt_idx  = '0;
      if (st_pw[p]) begin
        for (int k = SWB_N - 1; k >= 0; k--) begin
          if (valid_d[k] && (set_d[k] == st_set[p]) && (way_d[k] == st_way[p])) begin
            hit_e   = 1'b1;
            hit_idx = $clog2(SWB_N)'(k);
          end
          if (!valid_d[k]) begin
            has_free = 1'b1;
            free_idx = $clog2(SWB_N)'(k);
          end
        end

        tgt_idx = hit_e ? hit_idx : free_idx;
        if (hit_e || has_free) begin
          if (!hit_e) begin
            valid_d[tgt_idx] = 1'b1;
            set_d[tgt_idx]   = st_set[p];
            way_d[tgt_idx]   = st_way[p];
            bmask_d[tgt_idx] = wmask;
            data_d[tgt_idx]  = '0;
            strb_d[tgt_idx]  = '0;
          end else begin
            bmask_d[tgt_idx] = bmask_d[tgt_idx] | wmask;
          end
          for (int b = 0; b < SBW; b++) begin
            if (st_strb[p][b]) begin
              data_d[tgt_idx][(32'(st_word[p]) * SBW + b) * 8 +: 8] = st_data[p][8 * b +: 8];
              strb_d[tgt_idx][32'(st_word[p]) * SBW + b]            = 1'b1;
            end
          end
          for (int b = 0; b < SBW; b++) begin
            if (st_l2[p].strb[b]) begin
              data_d[tgt_idx][(32'(st_l2[p].word) * SBW + b) * 8 +: 8] = st_l2[p].data[8 * b +: 8];
              strb_d[tgt_idx][32'(st_l2[p].word) * SBW + b]            = 1'b1;
            end
          end
        end
`ifndef SYNTHESIS
        else begin
          ovf_dbg[p] = 1'b1;
        end
`endif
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
        set_q[k]   <= set_d[k];
        way_q[k]   <= way_d[k];
        bmask_q[k] <= bmask_d[k];
        data_q[k]  <= data_d[k];
        strb_q[k]  <= strb_d[k];
      end
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n) (ovf_dbg == '0));
`endif

endmodule
`default_nettype wire
