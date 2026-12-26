`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage2_comb (load ports)
// Stage 2, load side (pure combinational).  Priority for a granted load: WriteBuffer bypass > cache hit (updates
// PLRU) > ICache probe (lookup only) > MSHR hit > MSHR full > allocate a new MSHR entry (replays later as
// MSHR_HIT).  Replayed (bank-conflict) loads answer CONFLICT/retry, except the LSU ones whose hidden retry is
// issued by dcache_s1 (no response).
module dcache_s2_ld
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;
(
  input  logic [NLD-1:0]       slot_valid,
  input  logic [NLD-1:0]       slot_tlb_ok,             // VIPT registered S2 qualification
  input  logic [NLD-1:0]       slot_replayed,
  input  logic [NLD-1:0]       slot_pf,                 // prefetch tag probe (no LSU response)
  input  logic [NLD-1:0]       slot_perf_replay,
  input  logic [NLD-1:0]       slot_lsu,                // request of the LSU (not PTW/ICache route, not a probe)
  input  logic [WAYS-1:0]      rd_pf       [NLD],
  input  logic                 s2f_valid,
  input  logic [LINE_W-1:0]    s2f_line,
  input  logic                 fr_valid,
  input  logic [LINE_W-1:0]    fr_line,
  input  logic [LINE_BITS-1:0] fr_data,
  input  logic [PA_BITS-1:0]   slot_addr   [NLD],
  input  logic [NLD-1:0]       retry_issue,
  input  logic [2:0]           icache_req_s2,
  input  logic [WAYS-1:0]      rd_valid    [NLD],
  input  logic [NLD*WAYS*TAG_W-1:0] rd_tag,
  input  logic [NLD*WAYS*DW-1:0]    rd_data,
  input  logic [DW-1:0]          swb_byp_data [NLD][WAYS],
  input  logic [SBW-1:0]         swb_byp_strb [NLD][WAYS],
  input  logic [NLD-1:0]       byp_valid,
  input  logic [DW-1:0]          byp_data    [NLD],
  input  logic [NLD-1:0]       find_hit,
  input  logic [CNT_W-1:0]     free_in,
  output logic [NLD-1:0]       resp_valid,
  output logic [DW-1:0]        resp_data   [NLD],
  output logic [NLD-1:0]       resp_retry,
  output logic [NLD-1:0]       resp_bconf,              // 1 on S1 bank conflict (mem_route same-step retry)
  output logic [1:0]           resp_replay [NLD],
  output logic [NLD-1:0]       mreq_en,                 // allocate / request an MSHR entry
  output logic [NLD-1:0]       lu_en,                   // PLRU touch (cache hit)
  output logic [1:0]           lu_way      [NLD],
  output logic [WAYS-1:0]      lu_way_oh   [NLD],       // one-hot tag hit vector (checked by SVA in dcache)
  output logic [NLD-1:0]       cand_out,                // demand load MSHR allocation candidates (parallel prefix)
  output logic [NLD-1:0]       byp_and_hit,             // coverage only: WB bypass and cache hit at once
  // prefetch probe candidate (a miss nobody else has; MSHR space decided by the parent) and training events
  output logic [NLD-1:0]       pf_cand,
  output logic [NLD-1:0]       acc_valid,
  output logic [LINE_W-1:0]    acc_line    [NLD],
  output logic [NLD-1:0]       acc_miss,
  output logic [NLD-1:0]       acc_pf_hit,
  output logic [NLD-1:0]       dem_hit,                 // Zihpm PMU: demand LSU L1D load hits
  output logic [NLD-1:0]       pfc_en                   // first use of a prefetched line: clear its pf bit
);

  logic [NLD-1:0] cand_alloc, alloc_ok, pfc_raw;

  for (genvar i = 0; i < NLD; i++) begin : g_ld
    logic [WAYS-1:0]         hit_in, hit_sel;
    logic                    hit_any;
    logic [WAYS-1:0][DW-1:0] merged_way_data;
    logic [DW-1:0]           hit_data, fr_word, cache_or_fwd;
    logic                    probe, normal, sel_wb, fwd_pre, fwd_sel;
    logic [TAG_W-1:0]        tag;
    assign tag = slot_addr[i][PA_BITS-1 -: TAG_W];
    always_comb begin
      for (int w = 0; w < WAYS; w++) begin
        hit_in[w] = rd_valid[i][w] && (rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] == tag);
      end
    end
    assign hit_any      = |hit_in;
    assign lu_way_oh[i] = hit_in;
    // Non-critical 2-bit way index for PLRU / pfc_way (hit_in is strictly one-hot0 per set invariant)
    assign lu_way[i]    = {hit_in[3] | hit_in[2], hit_in[3] | hit_in[1]};

    // Pre-merge per-way Data SRAM output with pure-FF SWB bypass bytes IN PARALLEL with 20-bit Tag compare
    // using per-way/per-byte continuous assigns (no 2D unpacked array inside always_comb -> Verilator 8T MTask safe).
    for (genvar w = 0; w < WAYS; w++) begin : g_mw
      for (genvar b = 0; b < SBW; b++) begin : g_mb
        assign merged_way_data[w][8 * b +: 8] = swb_byp_strb[i][w][b]
          ? swb_byp_data[i][w][8 * b +: 8]
          : rd_data[(i * WAYS + w) * DW + 8 * b +: 8];
      end
    end

    logic dem, pfb, fill_same, wb_byp;
    assign normal = slot_valid[i] && slot_tlb_ok[i] && !slot_replayed[i] && !slot_pf[i];
    assign dem    = normal && !slot_perf_replay[i] && slot_lsu[i];
    // Suppress WB bypass when line is also active in MSHR (dirty synonym draining via WB while MSHR holds newer stores)
    assign wb_byp = byp_valid[i] && !find_hit[i];
    assign pfb    = |(hit_in & rd_pf[i]);
    assign fill_same = (s2f_valid && s2f_line == slot_addr[i][PA_BITS-1:OFF_W]) ||
                       (fr_valid && fr_line == slot_addr[i][PA_BITS-1:OFF_W]);
    assign pf_cand[i] = slot_valid[i] && slot_pf[i] && !byp_valid[i] && !hit_any && !fill_same && !find_hit[i];
    assign pfc_raw[i] = dem && !wb_byp && hit_any && pfb;
    assign dem_hit[i] = dem && !wb_byp && hit_any;
    assign acc_miss[i]   = dem && !wb_byp && !hit_any && !probe;
    assign acc_valid[i]  = acc_pf_hit[i] || acc_miss[i];
    assign acc_line[i]   = slot_addr[i][PA_BITS-1:OFF_W];
    assign probe  = icache_req_s2 == 3'(i);

    // Balanced S2 load data path:
    //  1) 4x16b sliced 4:1 one-hot cache-hit mux (splits hit_sel fanout 64->16; 0 when !normal or !hit_any)
    //  2) Early pure-FF same-cycle fill word (fr_word) OR'd in when fwd_pre && !hit_any (mutually exclusive with hit)
    //  3) Single root 2:1 mux puts WB bypass (byp_data) directly at resp_data output (1 gate after u_wb/byp_data!)
    assign hit_sel = hit_in & {WAYS{normal}};
    for (genvar s = 0; s < 4; s++) begin : g_hit_sl
      logic [15:0] sl_in [WAYS];
      for (genvar w = 0; w < WAYS; w++) begin : g_hw
        assign sl_in[w] = merged_way_data[w][s * 16 +: 16];
      end
      ttg_onehot_mux #(.N(WAYS), .W(16)) u_hit_data (
        .sel(hit_sel), .data(sl_in), .out(hit_data[s * 16 +: 16])
      );
    end
    assign fr_word      = line_word(fr_data, slot_addr[i][SB_OFF +: WORD_W]);
    assign sel_wb       = normal && wb_byp;
    assign fwd_pre      = normal && !probe && fr_valid && (slot_addr[i][PA_BITS-1:OFF_W] == fr_line);
    assign fwd_sel      = fwd_pre && !hit_any;
    assign cache_or_fwd = hit_data | ({DW{fwd_sel}} & fr_word);
    assign resp_data[i] = sel_wb ? byp_data[i] : cache_or_fwd;
    // miss without an MSHR entry yet (parallel prefix popcount vs free_in replaces 4-deep serial chain)
    assign cand_alloc[i] = normal && !wb_byp && !hit_any && !probe && !find_hit[i];
    if (i == 0) begin : g_rk0
      assign alloc_ok[0] = cand_alloc[0] && (free_in != '0);
    end else begin : g_rkn
      logic [$clog2(i + 1)-1:0] rank_i;
      ttg_popcount #(.N(i)) u_rk (.bits(cand_alloc[i-1:0]), .count(rank_i));
      assign alloc_ok[i] = cand_alloc[i] && (CNT_W'(rank_i) < free_in);
    end
    assign mreq_en[i]    = alloc_ok[i];
    assign lu_en[i]      = normal && !wb_byp && hit_any;
    assign byp_and_hit[i] = normal && wb_byp && hit_any;

    always_comb begin
      resp_valid[i]  = slot_valid[i] && slot_tlb_ok[i] && !slot_pf[i] && !(slot_replayed[i] && retry_issue[i]);
      resp_retry[i]  = slot_replayed[i];
      resp_bconf[i]  = slot_replayed[i];
      resp_replay[i] = REPLAY_CONFLICT;
      if (normal) begin
        resp_retry[i] = 1'b0;
        resp_bconf[i] = 1'b0;
        if (wb_byp) begin
          resp_replay[i] = REPLAY_HIT;
        end else if (hit_any) begin
          resp_replay[i] = REPLAY_HIT;
        end else if (probe) begin
          resp_retry[i]  = find_hit[i] || fill_same;
          resp_replay[i] = REPLAY_CONFLICT;
        end else if (find_hit[i] || alloc_ok[i]) begin
          resp_replay[i] = REPLAY_MSHR_HIT;
        end else begin
          resp_replay[i] = REPLAY_MSHR_FULL;
        end
      end
    end
  end
  // Under word-interleaved banking two loads can hit the same prefetched line in one cycle; only the lowest port
  // clears pf_q and reports first-use (acc_pf_hit), matching RealDcache::stage2 in-place pf_array clear.
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      logic dup_pfc;
      dup_pfc = 1'b0;
      for (int k = 0; k < i; k++) begin
        if (pfc_raw[k] && (slot_addr[k][PA_BITS-1:OFF_W] == slot_addr[i][PA_BITS-1:OFF_W])) dup_pfc = 1'b1;
      end
      pfc_en[i]     = pfc_raw[i] && !dup_pfc;
      acc_pf_hit[i] = pfc_en[i];
    end
  end
  assign cand_out = cand_alloc;
endmodule
`default_nettype wire
