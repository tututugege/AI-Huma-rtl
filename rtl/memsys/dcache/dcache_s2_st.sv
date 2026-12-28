`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage2_comb (store ports)
// Stage 2, store side (pure combinational), for a granted store slot, in priority order:
//   1. same line as the fill request of this tick: HIT, the store is merged into the next fill snapshot (mrg_en);
//   2. cache hit: HIT + word write + PLRU touch;
//   3. miss: WB merge ok -> HIT, WB merge busy -> CONFLICT, existing MSHR entry -> HIT (merge request),
//      no free entry -> MSHR_FULL, else allocate -> HIT.
// The C++ also merges into the fill write of stage 2 and answers CONFLICT for a hit on the way being filled; both
// need a granted store in the bank of the fill that is in stage 2, which stage 1 never grants (notes section 4).
// Replayed slots: CONFLICT (no retry field for stores), or no response when dcache_s1 issues the hidden retry.
module dcache_s2_st
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_FULL;
(
  input  logic [NST-1:0]       slot_valid,
  input  logic [NST-1:0]       slot_replayed,
  input  logic [PA_BITS-1:0]   slot_addr   [NST],
  input  logic [NST-1:0]       retry_issue,
  input  logic [WAYS-1:0]      rd_valid    [NST],
  input  logic [NST*WAYS*TAG_W-1:0] rd_tag,
  input  logic [NST-1:0]       wb_mrg_ok,
  input  logic [NST-1:0]       wb_mrg_busy,
  input  logic [NST-1:0]           find_hit,
  input  logic [NST-1:0]           find_st_dirty,
  input  logic [CNT_W-1:0]         free_in,                 // total free MSHR entries at start of stage 2
  input  logic [ST_POOL_CNT_W-1:0] st_pool_free_in,         // A7: free store-merge pool entries at start of stage 2
  input  logic [NLD-1:0]           ld_cand,                 // load MSHR allocation candidates (parallel prefix)
  // fill request of this tick (before forwarding; only valid/line are used)
  input  logic                 syn_blocks_banks,
  input  logic                 fr_valid,
  input  logic [LINE_W-1:0]    fr_line,
  output logic [NST-1:0]       resp_valid,
  output logic [1:0]           resp_replay [NST],
  output logic [NST-1:0]       mreq_en,
  output logic [NST-1:0]       pw_en,                   // word write into the cache
  output logic [1:0]           pw_way      [NST],
  output logic [NST-1:0]       lu_en,
  output logic [NST-1:0]       mrg_en,                  // merge into the next fill snapshot
  output logic [NST-1:0]       cand_out                 // store MSHR allocation candidates
);

  logic [NST-1:0]   cand_alloc, alloc_ok, st_pool_ok, mrg_hit_ok;

  assign cand_out = cand_alloc;

  for (genvar i = 0; i < NST; i++) begin : g_st
    logic [WAYS-1:0] hit_in, hit_oh;
    logic            hit_any, normal, to_fill;
    logic [1:0]      hit_way;
    logic [TAG_W-1:0] tag;
    assign tag = slot_addr[i][PA_BITS-1 -: TAG_W];
    always_comb begin
      for (int w = 0; w < WAYS; w++) begin
        hit_in[w] = rd_valid[i][w] && (rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] == tag);
      end
    end
    ttg_first_set #(.N(WAYS)) u_hit (.req(hit_in), .onehot(hit_oh), .any(hit_any));
    always_comb begin
      hit_way = '0;
      for (int w = 0; w < WAYS; w++) if (hit_oh[w]) hit_way = 2'(w);
    end

    logic st_wb_mrg, st_wb_busy;
    assign normal       = slot_valid[i] && !slot_replayed[i];
    // Only take direct fill-snapshot merge when S1 is not blocked by SYN_EVICT (else fall through to MSHR merge)
    assign to_fill      = normal && !syn_blocks_banks && fr_valid && (slot_addr[i][PA_BITS-1:OFF_W] == fr_line);
    // If line is in BOTH WB (dirty old synonym draining) and MSHR, merge into MSHR so younger bytes overlay WB!
    assign st_wb_mrg    = !find_hit[i] && wb_mrg_ok[i];
    assign st_wb_busy   = !find_hit[i] && wb_mrg_busy[i];
    // miss path: first of WB merge / existing entry (needs store pool if !find_st_dirty) / new MSHR+pool alloc
    if (i == 0) begin : g_sp0
      assign st_pool_ok[0] = (st_pool_free_in != '0);
    end else begin : g_spn
      logic [i-1:0] prev_need_sp;
      logic [$clog2(i + 1)-1:0] sp_rank_i;
      for (genvar j = 0; j < i; j++) begin : g_sp_prev
        assign prev_need_sp[j] = cand_alloc[j] || (mrg_hit_ok[j] && !find_st_dirty[j]);
      end
      ttg_popcount #(.N(i)) u_sp_rk (.bits(prev_need_sp), .count(sp_rank_i));
      assign st_pool_ok[i] = (ST_POOL_CNT_W'(sp_rank_i) < st_pool_free_in);
    end
    assign mrg_hit_ok[i] = find_hit[i] && (find_st_dirty[i] || st_pool_ok[i]);
    // Gate cand_alloc with st_pool_ok so a store rejected by a full store pool does NOT block prefetch MSHR alloc
    assign cand_alloc[i] = normal && !to_fill && !hit_any && !st_wb_mrg && !st_wb_busy && !find_hit[i] && st_pool_ok[i];
    if (i == 0) begin : g_rk0
      logic [$clog2(NLD + 1)-1:0] rank_i;
      ttg_popcount #(.N(NLD)) u_rk (.bits(ld_cand), .count(rank_i));
      assign alloc_ok[0] = cand_alloc[0] && (CNT_W'(rank_i) < free_in);
    end else begin : g_rkn
      logic [$clog2(NLD + i + 1)-1:0] rank_i;
      ttg_popcount #(.N(NLD + i)) u_rk (.bits({cand_alloc[i-1:0], ld_cand}), .count(rank_i));
      assign alloc_ok[i] = cand_alloc[i] && (CNT_W'(rank_i) < free_in);
    end

    assign mrg_en[i] = to_fill;
    assign pw_en[i]  = normal && !to_fill && hit_any;
    assign pw_way[i] = hit_way;
    assign lu_en[i]  = pw_en[i];
    assign mreq_en[i] = normal && !to_fill && !hit_any && !st_wb_mrg && !st_wb_busy &&
                        (mrg_hit_ok[i] || alloc_ok[i]);

    always_comb begin
      resp_valid[i]  = slot_valid[i] && !(slot_replayed[i] && retry_issue[i]);
      resp_replay[i] = REPLAY_CONFLICT;
      if (normal) begin
        if (to_fill) begin
          resp_replay[i] = REPLAY_HIT;
        end else if (hit_any) begin
          resp_replay[i] = REPLAY_HIT;
        end else if (st_wb_mrg) begin
          resp_replay[i] = REPLAY_HIT;
        end else if (st_wb_busy) begin
          resp_replay[i] = REPLAY_CONFLICT;
        end else if (mrg_hit_ok[i] || alloc_ok[i]) begin
          resp_replay[i] = REPLAY_HIT;
        end else begin
          resp_replay[i] = REPLAY_MSHR_FULL;
        end
      end
    end
  end

endmodule
`default_nettype wire
