`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage2_comb (fill + VIPT P2 3-Color compare + SYN_EVICT_S2)
// Stage 2, fill & VIPT probe side:
// 1. Normal fill (`s2f_valid`): picks victim way (first invalid else PLRU), pushes dirty victim to WB using
//    24-bit full PPN tag PA reconstruction {fs_tag[victim], s2f_line[5:0]}.
// 2. Independent `SYN_EVICT_S2` (`probe_syn.state == SYN_EVICT_S2`): inspects live fs_valid/fs_dirty/fs_tag[syn_way]
//    (clean -> invalidate in place; dirty -> merge SWB via fs_evict_out + push WB + invalidate; WB full -> hold).
// 3. Stage `P2` (`probe_p2.valid`): parallel PROBE_PORTSx4x24-bit tag compare on probe_snap_* outputting ONLY to
//    next-cycle FF D-pins (`syn_after_s2`, `p2_clear_inflight`) and MSHR (`probe_resp_*`) with ZERO S1 SRAM/arb path.
// 4. Exports `dirty_evict_valid/line` (normal dirty eviction OR dirty synonym eviction) and `wb_has_mask`.
module dcache_s2_fill
  import dcache_pkg::*;
  import ttg_util_pkg::ttg_plru4_victim;
(
  input  logic                 s2f_valid,
  input  logic [MSHR_IDW-1:0]  s2f_id,
  input  logic                 s2f_dirty,
  input  logic [LINE_W-1:0]    s2f_line,
  input  logic [LINE_BITS-1:0] s2f_data,
  // snapshot of the set (fs_set = s2f_set for normal fill, or probe_syn.syn_set for SYN_EVICT_S2)
  input  logic [WAYS-1:0]      fs_valid,
  input  logic [WAYS-1:0]      fs_dirty,
  input  logic [TAG_W-1:0]     fs_tag   [WAYS],
  input  logic [LINE_BITS-1:0] fs_line  [WAYS],
  input  logic [2:0]           fs_plru,
  input  logic                 wb_has_room,
  // VIPT Scheme B P2 & SYN_EVICT_S2 inputs
  input  probe_p2_t            probe_p2,
  input  syn_evict_t           probe_syn,
  input  logic [PROBE_PORTS-1:0] probe_snap_valid,
  input  logic [SET_W-1:0]       probe_snap_set [PROBE_PORTS],
  input  logic [WAYS-1:0]        probe_snap_way_valid [PROBE_PORTS],
  input  logic [WAYS*TAG_W-1:0]  probe_snap_tag [PROBE_PORTS],
  input  logic [MSHR_N-1:0]      mshr_valid_mask,
  input  logic [LINE_W-1:0]      mshr_line_addr [MSHR_N],
  input  logic [WB_N-1:0]        wb_valid_mask,
  input  logic [LINE_W-1:0]      wb_line_addr   [WB_N],
  // fill write (array write + mshr_fill wakeup)
  output logic                 fill_valid,
  output logic [1:0]           fill_victim,
  output logic [1:0]           fill_way_tgt,
  output logic [WAYS-1:0]      fill_way_oh,
  output logic [WAYS-1:0]      fill_clear_oh,
  output logic                 fill_dirty,
  output logic [LINE_BITS-1:0] fill_data,
  // fill acknowledge to the MSHR
  output logic                 fill_done,
  output logic [MSHR_IDW-1:0]  fill_done_id,
  // evicted dirty line -> WriteBuffer (normal dirty fill victim OR dirty synonym eviction)
  output logic                 evict_valid,
  output logic [LINE_W-1:0]    evict_line,
  output logic [LINE_BITS-1:0] evict_data,
  // synonym invalidation & SWB eviction merge/clear
  output logic                 syn_inval_en,
  output logic [SET_W-1:0]     syn_inval_set,
  output logic [1:0]           syn_inval_way,
  output logic                 syn_evict_swb_en,
  output logic [SET_W-1:0]     syn_evict_swb_set,
  output logic [1:0]           syn_evict_swb_way,
  // 3-Color Probe feedback, dirty-eviction snoop & WB-presence mask -> MSHR / mem_route
  output logic                 probe_resp_valid,
  output logic [MSHR_IDW-1:0]  probe_resp_id,
  output logic                 probe_resp_done,
  output logic                 probe_resp_syn_dirty,
  output logic                 dirty_evict_valid,
  output logic [LINE_W-1:0]    dirty_evict_line,
  output logic [MSHR_N-1:0]    wb_has_mask,
  // Next-cycle FF D-pin feedback -> dcache_s1 (zero S1 SRAM / bank arb path!)
  output syn_evict_t           syn_after_s2,
  output logic [MSHR_N-1:0]    p2_clear_inflight
);

  logic [TAG_W-1:0]      fill_tag;
  logic [PAGE_SET_W-1:0] fill_pg_set;
  assign fill_tag    = s2f_line[LINE_W-1 -: TAG_W];
  assign fill_pg_set = s2f_line[PAGE_SET_W-1:0];

  // ---- victim: first invalid way, else PLRU ----
  logic [WAYS-1:0] inv_oh, victim_oh;
  logic            any_invalid;
  logic [1:0]      victim;
  ttg_first_set #(.N(WAYS)) u_inv (.req(~fs_valid), .onehot(inv_oh), .any(any_invalid));
  always_comb begin
    victim = ttg_plru4_victim(fs_plru);
    if (any_invalid) begin
      victim = '0;
      for (int w = 0; w < WAYS; w++) if (inv_oh[w]) victim = 2'(w);
    end
    victim_oh = any_invalid ? inv_oh : (WAYS'(1) << ttg_plru4_victim(fs_plru));
  end

  // ---- way already holding the line ----
  logic [WAYS-1:0] tag_match_oh;
  logic            tag_match_any;
  logic [WAYS-1:0] tag_match_in;
  always_comb begin
    for (int w = 0; w < WAYS; w++) tag_match_in[w] = fs_valid[w] && (fs_tag[w] == fill_tag);
  end
  ttg_first_set #(.N(WAYS)) u_tag (.req(tag_match_in), .onehot(tag_match_oh), .any(tag_match_any));
  assign fill_way_oh = tag_match_any ? tag_match_oh : victim_oh;
  always_comb begin
    fill_way_tgt = victim;
    if (tag_match_any) begin
      for (int w = 0; w < WAYS; w++) if (tag_match_oh[w]) fill_way_tgt = 2'(w);
    end
  end

  // ---- normal fill decisions ----
  logic              victim_dirty, fill_evict_valid, is_syn_s2;
  logic [LINE_W-1:0] fill_evict_line, dp_line_fast;
  assign is_syn_s2        = (probe_syn.state == SYN_EVICT_S2);
  assign victim_dirty     = fs_valid[victim] && fs_dirty[victim];
  assign fill_valid       = s2f_valid && (!victim_dirty || wb_has_room);
  assign fill_evict_valid = s2f_valid && victim_dirty && wb_has_room;
  assign fill_done        = fill_valid;
  assign fill_done_id     = s2f_id;
  assign fill_evict_line  = {fs_tag[victim], fill_pg_set};
  // s2f_valid and SYN_EVICT_S2 are structurally mutually exclusive (syn_blocks_banks), so the eviction line
  // address depends ONLY on pure-FF is_syn_s2 and fs_tag[victim] — never waiting on SYN_EVICT_S2 tag compare.
  assign dp_line_fast     = is_syn_s2 ? probe_syn.pa_line : fill_evict_line;
  assign fill_victim      = victim;
  assign fill_clear_oh    = (WAYS'(1) << victim) | tag_match_in;
  assign fill_data        = s2f_data;
  assign fill_dirty       = s2f_dirty;

  // Helper: check if physical line is in WriteBuffer OR pushed this cycle
  function automatic logic check_wb_has_line(
    input logic              dp_v,
    input logic [LINE_W-1:0] dp_line,
    input logic [LINE_W-1:0] pa_line
  );
    logic hit;
    hit = dp_v && (dp_line == pa_line);
    for (int k = 0; k < WB_N; k++) begin
      if (wb_valid_mask[k] && (wb_line_addr[k] == pa_line)) hit = 1'b1;
    end
    return hit;
  endfunction

  // ---- Stage P2 (PROBE_PORTSx4x24b parallel tag compare) & SYN_EVICT_S2 ----
  logic syn_evict_valid;

  always_comb begin
    logic              dp_v;
    logic              hit_any;
    logic [SET_W-1:0]  hit_set;
    logic [1:0]        hit_way;
    logic              p2_owned_by_syn;
    logic [1:0]        syn_w;
    logic [TAG_W-1:0]  syn_ptag;
    logic              still_there;
    logic              in_wb;

    syn_after_s2         = probe_syn;
    p2_clear_inflight    = '0;
    syn_inval_en         = 1'b0;
    // Drive set/way unconditionally from pure-FF probe_syn (breaks u_tag_fs_sram -> set-compare in u_swb & u_arr!)
    syn_inval_set        = probe_syn.syn_set;
    syn_inval_way        = probe_syn.syn_way;
    syn_evict_swb_en     = 1'b0;
    syn_evict_swb_set    = probe_syn.syn_set;
    syn_evict_swb_way    = probe_syn.syn_way;
    syn_evict_valid      = 1'b0;
    probe_resp_valid     = 1'b0;
    probe_resp_id        = '0;
    probe_resp_done      = 1'b0;
    probe_resp_syn_dirty = 1'b0;

    dp_v        = fill_evict_valid;
    hit_any     = 1'b0;
    hit_set     = '0;
    hit_way     = 2'd0;
    p2_owned_by_syn = 1'b0;
    syn_w       = 2'd0;
    syn_ptag    = '0;
    still_there = 1'b0;
    in_wb       = 1'b0;

    // 1. SYN_EVICT_S2
    if (is_syn_s2) begin
      if (!mshr_valid_mask[probe_syn.mshr_id]) begin
        p2_clear_inflight[probe_syn.mshr_id] = 1'b1;
        syn_after_s2 = '0;
      end else begin
        syn_w       = probe_syn.syn_way;
        syn_ptag    = probe_syn.pa_line[LINE_W-1 -: TAG_W];
        still_there = fs_valid[syn_w] && (fs_tag[syn_w] == syn_ptag);
        if (!still_there) begin
          in_wb                = check_wb_has_line(dp_v, dp_line_fast, probe_syn.pa_line);
          probe_resp_valid     = 1'b1;
          probe_resp_id        = probe_syn.mshr_id;
          probe_resp_done      = !in_wb;
          probe_resp_syn_dirty = in_wb;
          p2_clear_inflight[probe_syn.mshr_id] = 1'b1;
          syn_after_s2         = '0;
        end else if (!fs_dirty[syn_w]) begin
          // Clean synonym: invalidate in place
          syn_inval_en         = 1'b1;
          syn_inval_set        = probe_syn.syn_set;
          syn_inval_way        = syn_w;
          probe_resp_valid     = 1'b1;
          probe_resp_id        = probe_syn.mshr_id;
          probe_resp_done      = 1'b1;
          probe_resp_syn_dirty = 1'b0;
          p2_clear_inflight[probe_syn.mshr_id] = 1'b1;
          syn_after_s2         = '0;
        end else if (wb_has_room) begin
          // Dirty synonym: merge SWB via fs_evict_out, push to WB, invalidate old slot & SWB
          syn_evict_valid      = 1'b1;
          dp_v                 = 1'b1;
          syn_inval_en         = 1'b1;
          syn_inval_set        = probe_syn.syn_set;
          syn_inval_way        = syn_w;
          syn_evict_swb_en     = 1'b1;
          syn_evict_swb_set    = probe_syn.syn_set;
          syn_evict_swb_way    = syn_w;
          probe_resp_valid     = 1'b1;
          probe_resp_id        = probe_syn.mshr_id;
          probe_resp_done      = 1'b0;
          probe_resp_syn_dirty = 1'b1;
          p2_clear_inflight[probe_syn.mshr_id] = 1'b1;
          syn_after_s2         = '0;
        end else begin
          // WB full: hold SYN_EVICT_S2
          syn_after_s2 = probe_syn;
        end
      end
    end

    // 2. Stage P2 (PROBE_PORTSx4x24b parallel tag compare)
    for (int p = 0; p < PROBE_PORTS; p++) begin
      if (probe_snap_valid[p]) begin
        for (int w = 0; w < WAYS; w++) begin
          if (probe_snap_way_valid[p][w] &&
              (probe_snap_tag[p][w * TAG_W +: TAG_W] == probe_p2.pa_line[LINE_W-1 -: TAG_W])) begin
            hit_any = 1'b1;
            hit_set = probe_snap_set[p];
            hit_way = 2'(w);
          end
        end
      end
    end

    p2_owned_by_syn = (probe_syn.state != SYN_IDLE) && (probe_syn.mshr_id == probe_p2.mshr_id);
    if (probe_p2.valid) begin
      if (!mshr_valid_mask[probe_p2.mshr_id]) begin
        p2_clear_inflight[probe_p2.mshr_id] = 1'b1;
      end else if (!p2_owned_by_syn) begin
        if (probe_p2.skip_sram) begin
          if (!probe_resp_valid) begin
            in_wb                = check_wb_has_line(dp_v, dp_line_fast, probe_p2.pa_line);
            probe_resp_valid     = 1'b1;
            probe_resp_id        = probe_p2.mshr_id;
            probe_resp_done      = !in_wb;
            probe_resp_syn_dirty = in_wb;
          end
          p2_clear_inflight[probe_p2.mshr_id] = 1'b1;
        end else if (hit_any) begin
          if (syn_after_s2.state == SYN_IDLE) begin
            syn_after_s2 = '{state: SYN_EVICT_S1, mshr_id: probe_p2.mshr_id, pa_line: probe_p2.pa_line,
                             syn_set: hit_set, syn_way: hit_way};
          end else begin
            p2_clear_inflight[probe_p2.mshr_id] = 1'b1;
          end
        end else if (probe_p2.is_final) begin
          if (!probe_resp_valid) begin
            in_wb                = check_wb_has_line(dp_v, dp_line_fast, probe_p2.pa_line);
            probe_resp_valid     = 1'b1;
            probe_resp_id        = probe_p2.mshr_id;
            probe_resp_done      = !in_wb;
            probe_resp_syn_dirty = in_wb;
          end
          p2_clear_inflight[probe_p2.mshr_id] = 1'b1;
        end
      end
    end

    // 3. Export dirty eviction & per-MSHR WB presence mask
    evict_valid       = fill_evict_valid || syn_evict_valid;
    evict_line        = dp_line_fast;
    evict_data        = is_syn_s2 ? fs_line[probe_syn.syn_way] : fs_line[victim];
    dirty_evict_valid = dp_v;
    dirty_evict_line  = dp_line_fast;

    // Pure-FF WB presence mask: dp_v && (dp_line_fast == mshr_line_addr[j]) is redundant because dcache_mshr
    // Step 2 already gates release with !evict_hit_now (cuts 16x30b comparators & ~7 lv off Tag SRAM!)
    wb_has_mask = '0;
    for (int j = 0; j < MSHR_N; j++) begin
      if (mshr_valid_mask[j]) begin
        for (int k = 0; k < WB_N; k++) begin
          if (wb_valid_mask[k] && (wb_line_addr[k] == mshr_line_addr[j])) wb_has_mask[j] = 1'b1;
        end
      end
    end
  end

endmodule
`default_nettype wire
