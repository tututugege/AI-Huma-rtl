// SVA checker bound to dcache (64 KiB 4-way VIPT Scheme B L1D; simulation/formal only).
// Strictly guarded by `ifndef SYNTHESIS for zero synthesis impact.
`default_nettype none
`ifndef SYNTHESIS

module sva_dcache_vipt
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
(
  input logic                      clk,
  input logic                      rst_n,
  // Stage-2 load/store slot metadata & tag lookup outputs
  input logic [NSLOT-1:0]          slot_valid,
  input logic [NLD-1:0]            slot_tlb_ok,
  input logic [NSLOT-1:0]          slot_replayed,
  input logic [PA_BITS-1:0]        st_addr         [NST],
  input logic [WAYS-1:0]           ld_lu_way_oh    [NLD],
  input logic [WAYS-1:0]           st_rd_valid     [NST],
  input logic [NST*WAYS*TAG_W-1:0] st_rd_tag,
  // Fill & VIPT synonym eviction state
  input logic                      s2f_valid,
  input logic [1:0]                s2f_vcolor,
  input logic [LINE_W-1:0]         s2f_line,
  input logic [WAYS-1:0]           fs_valid,
  input logic [WAYS-1:0]           fs_dirty,
  input logic [TAG_W-1:0]          fs_tag          [WAYS],
  input logic                      fill_valid,
  input logic [1:0]                fill_victim,
  input logic [1:0]                fill_way_tgt,
  input logic                      fill_done,
  input logic [MSHR_IDW-1:0]       fill_done_id,
  input logic                      evict_valid,
  input logic [LINE_W-1:0]         evict_line,
  input logic                      dirty_evict_valid,
  input logic                      syn_inval_en,
  input logic                      syn_evict_swb_en,
  input logic                      probe_resp_valid,
  input logic                      probe_resp_done,
  input logic                      probe_resp_syn_dirty,
  /* verilator lint_off UNUSEDSIGNAL */ // syn_set field unused in SVA
  input syn_evict_t                probe_syn,
  /* verilator lint_on UNUSEDSIGNAL */
  // Array valid bits (for VIPT Single-Color Residency shadow check)
  input logic [SETS-1:0][WAYS-1:0] arr_valid_q,
  // MSHR internal state & handshake
  input logic [MSHR_N-1:0]         mshr_valid_q,
  input logic [MSHR_N-1:0]         mshr_valid_a,
  input logic [MSHR_N-1:0]         mshr_issued_q,
  input logic [MSHR_N-1:0]         mshr_nofill_q,
  input logic [MSHR_N-1:0]         mshr_discard_spec_q,
  input logic [MSHR_N-1:0]         mshr_alloc_en,
  input logic [MSHR_N-1:0]         mshr_valid_mask,
  input logic [LINE_W-1:0]         mshr_line_q     [MSHR_N],
  input logic [MSHR_IDW:0]         mshr_n_valid_q,
  input logic [CNT_W-1:0]          mshr_free,
  input logic                      mshr_hold_valid_q,
  input logic [MSHR_IDW-1:0]       mshr_hold_id_q,
  input logic                      mshr_resp_valid,
  input logic                      mshr_resp_ready,
  input logic [7:0]                mshr_resp_id,
  // WriteBuffer internal state & handshake
  input logic [WB_N-1:0]           wb_valid_q,
  input logic [CNT_W-1:0]          wb_count_q,
  input logic [CNT_W-1:0]          wb_free,
  input logic                      wb_has_room,
  input logic                      wb_resp_valid,
  // SWB internal state
  input logic [SWB_N-1:0]          swb_valid_q,
  input logic [SET_W-1:0]          swb_set_q       [SWB_N],
  input logic [1:0]                swb_way_q       [SWB_N],
  input logic [WBANKS-1:0]         swb_bmask_q     [SWB_N],
  input logic [NST-1:0]            swb_ovf_dbg
);

  // =========================================================================
  // 1. VIPT Tag Way-Hit $onehot0 (Load, Store, Fill) & Single-Color Residency
  // =========================================================================
  for (genvar i = 0; i < NLD; i++) begin : g_ld_oh
    a_dc_ld_tag_oh0: assert property (@(posedge clk) disable iff (!rst_n)
      (slot_valid[i] && slot_tlb_ok[i] && !slot_replayed[i]) |-> $onehot0(ld_lu_way_oh[i]))
      else $error("[SVA_DCACHE] load slot %0d duplicate tag way hit: %b", i, ld_lu_way_oh[i]);
  end

  logic [WAYS-1:0] st_hit_oh [NST];
  for (genvar i = 0; i < NST; i++) begin : g_st_oh
    always_comb begin
      for (int w = 0; w < WAYS; w++) begin
        st_hit_oh[i][w] = st_rd_valid[i][w] &&
                          (st_rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] == st_addr[i][PA_BITS-1 -: TAG_W]);
      end
    end
    a_dc_st_tag_oh0: assert property (@(posedge clk) disable iff (!rst_n)
      (slot_valid[NLD + i] && !slot_replayed[NLD + i]) |-> $onehot0(st_hit_oh[i]))
      else $error("[SVA_DCACHE] store slot %0d duplicate tag way hit: %b", i, st_hit_oh[i]);
  end

  logic [WAYS-1:0] fs_hit_oh;
  always_comb begin
    for (int w = 0; w < WAYS; w++) begin
      fs_hit_oh[w] = fs_valid[w] && (fs_tag[w] == s2f_line[LINE_W-1 -: TAG_W]);
    end
  end
  a_dc_fs_tag_oh0: assert property (@(posedge clk) disable iff (!rst_n)
    s2f_valid |-> $onehot0(fs_hit_oh))
    else $error("[SVA_DCACHE] fill snapshot duplicate tag way hit: %b", fs_hit_oh);

  // Shadow tag mirror updated synchronously on fills to check VIPT Single-Color Residency
  logic [TAG_W-1:0] shadow_tag_q [SETS][WAYS];
  wire [SET_W-1:0]  fw_set = {s2f_vcolor, s2f_line[PAGE_SET_W-1:0]};
  wire [TAG_W-1:0]  fw_tag = s2f_line[LINE_W-1 -: TAG_W];

  always_ff @(posedge clk) begin
    if (rst_n && fill_valid) shadow_tag_q[fw_set][fill_way_tgt] <= fw_tag;
  end

  logic vipt_dup_color, vipt_dup_way;
  always_comb begin
    vipt_dup_color = 1'b0;
    vipt_dup_way   = 1'b0;
    if (fill_valid) begin
      for (int c = 0; c < 4; c++) begin
        if (2'(c) != s2f_vcolor) begin
          for (int w = 0; w < WAYS; w++) begin
            if (arr_valid_q[{2'(c), s2f_line[PAGE_SET_W-1:0]}][w] &&
                (shadow_tag_q[{2'(c), s2f_line[PAGE_SET_W-1:0]}][w] == fw_tag)) begin
              vipt_dup_color = 1'b1;
            end
          end
        end
      end
      for (int w = 0; w < WAYS; w++) begin
        if ((2'(w) != fill_way_tgt) && arr_valid_q[fw_set][w] && (shadow_tag_q[fw_set][w] == fw_tag)) begin
          vipt_dup_way = 1'b1;
        end
      end
    end
  end

  a_dc_vipt_single_color: assert property (@(posedge clk) disable iff (!rst_n)
    !vipt_dup_color)
    else $error("[SVA_DCACHE] VIPT single-color residency violated on fill set=%0h tag=%0h", fw_set, fw_tag);

  a_dc_vipt_no_dup_way: assert property (@(posedge clk) disable iff (!rst_n)
    !vipt_dup_way)
    else $error("[SVA_DCACHE] duplicate tag across ways in set=%0h tag=%0h on fill", fw_set, fw_tag);

  // =========================================================================
  // 2. MSHR Entry Uniqueness (no two active MSHRs allocate same cache line)
  // =========================================================================
  logic mshr_dup_line;
  always_comb begin
    mshr_dup_line = 1'b0;
    for (int i = 0; i < MSHR_N; i++) begin
      for (int j = i + 1; j < MSHR_N; j++) begin
        if (mshr_valid_q[i] && mshr_valid_q[j] && (mshr_line_q[i] == mshr_line_q[j])) begin
          mshr_dup_line = 1'b1;
        end
      end
    end
  end

  a_dc_mshr_unique_line: assert property (@(posedge clk) disable iff (!rst_n)
    !mshr_dup_line)
    else $error("[SVA_DCACHE] duplicate cache line across active MSHR entries (valid=%b)", mshr_valid_q);

  a_dc_mshr_no_overwrite: assert property (@(posedge clk) disable iff (!rst_n)
    (mshr_alloc_en & mshr_valid_a) == '0)
    else $error("[SVA_DCACHE] MSHR alloc_en=%b overwrote active valid_a=%b", mshr_alloc_en, mshr_valid_a);

  // =========================================================================
  // 3. Dirty Synonym Eviction (SYN_EVICT_S1/S2) Protocol & No Lost Dirty WB
  // =========================================================================
  a_dc_syn_state_legal: assert property (@(posedge clk) disable iff (!rst_n)
    probe_syn.state inside {SYN_IDLE, SYN_EVICT_S1, SYN_EVICT_S2})
    else $error("[SVA_DCACHE] illegal probe_syn.state=%0d", probe_syn.state);

  a_dc_syn_idle_no_jump_s2: assert property (@(posedge clk) disable iff (!rst_n)
    (probe_syn.state == SYN_IDLE) |=> (probe_syn.state != SYN_EVICT_S2))
    else $error("[SVA_DCACHE] illegal SYN_IDLE -> SYN_EVICT_S2 jump");

  a_dc_syn_fill_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(s2f_valid && (probe_syn.state == SYN_EVICT_S2)))
    else $error("[SVA_DCACHE] s2f_valid and SYN_EVICT_S2 active simultaneously");

  a_dc_fill_inval_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(fill_valid && syn_inval_en))
    else $error("[SVA_DCACHE] fill_valid and syn_inval_en active simultaneously");

  wire syn_s2_live = (probe_syn.state == SYN_EVICT_S2) && mshr_valid_mask[probe_syn.mshr_id];
  wire syn_still_present = syn_s2_live && fs_valid[probe_syn.syn_way] &&
                           (fs_tag[probe_syn.syn_way] == probe_syn.pa_line[LINE_W-1 -: TAG_W]);
  wire syn_is_dirty = syn_still_present && fs_dirty[probe_syn.syn_way];

  a_dc_syn_dirty_evict_wb: assert property (@(posedge clk) disable iff (!rst_n)
    (syn_is_dirty && wb_has_room) |->
      (evict_valid && dirty_evict_valid && (evict_line == probe_syn.pa_line) &&
       syn_inval_en && syn_evict_swb_en && probe_resp_valid && probe_resp_syn_dirty && !probe_resp_done))
    else $error("[SVA_DCACHE] dirty synonym eviction protocol mismatch / lost dirty WB (line=%0h)",
                probe_syn.pa_line);

  a_dc_syn_dirty_wb_full_hold: assert property (@(posedge clk) disable iff (!rst_n)
    (syn_is_dirty && !wb_has_room) |-> (!syn_inval_en && !evict_valid))
    else $error("[SVA_DCACHE] dirty synonym evicted/invalidated while WB full!");

  a_dc_syn_dirty_wb_full_stay: assert property (@(posedge clk) disable iff (!rst_n)
    (syn_is_dirty && !wb_has_room) |=> (probe_syn.state == SYN_EVICT_S2))
    else $error("[SVA_DCACHE] SYN_EVICT_S2 failed to hold while WB full!");

  a_dc_fill_dirty_evict_wb: assert property (@(posedge clk) disable iff (!rst_n)
    (fill_valid && fs_valid[fill_victim] && fs_dirty[fill_victim]) |-> (evict_valid && wb_has_room))
    else $error("[SVA_DCACHE] dirty fill victim lost (fill_valid=1, victim_dirty=1, evict=%0b, wb_room=%0b)",
                evict_valid, wb_has_room);

  // =========================================================================
  // 4. SWB / WB / MSHR Valid-Count Bounds & No Overflow
  // =========================================================================
  a_dc_mshr_cnt_match: assert property (@(posedge clk) disable iff (!rst_n)
    (mshr_n_valid_q == (MSHR_IDW + 1)'($countones(mshr_valid_q))) &&
    (int'(mshr_n_valid_q) <= MSHR_N) && (int'(mshr_free) <= MSHR_N))
    else $error("[SVA_DCACHE] MSHR count/free mismatch: n_valid_q=%0d pop=%0d free=%0d",
                mshr_n_valid_q, $countones(mshr_valid_q), mshr_free);

  a_dc_wb_cnt_bounds: assert property (@(posedge clk) disable iff (!rst_n)
    (int'(wb_count_q) <= WB_N) && (wb_count_q == CNT_W'($countones(wb_valid_q))) &&
    (int'(wb_free) <= WB_N))
    else $error("[SVA_DCACHE] WB count/free mismatch: count_q=%0d pop=%0d free=%0d",
                wb_count_q, $countones(wb_valid_q), wb_free);

  a_dc_wb_no_overflow: assert property (@(posedge clk) disable iff (!rst_n)
    !(evict_valid && !wb_has_room))
    else $error("[SVA_DCACHE] WB push while full (evict_valid=1, wb_has_room=0)");

  a_dc_swb_no_overflow: assert property (@(posedge clk) disable iff (!rst_n)
    (swb_ovf_dbg == '0) && ($countones(swb_valid_q) <= SWB_N))
    else $error("[SVA_DCACHE] SWB overflow detected: ovf=%b valid=%b", swb_ovf_dbg, swb_valid_q);

  logic swb_dup_key, swb_empty_bmask;
  always_comb begin
    swb_dup_key     = 1'b0;
    swb_empty_bmask = 1'b0;
    for (int i = 0; i < SWB_N; i++) begin
      if (swb_valid_q[i] && (swb_bmask_q[i] == '0)) swb_empty_bmask = 1'b1;
      for (int j = i + 1; j < SWB_N; j++) begin
        if (swb_valid_q[i] && swb_valid_q[j] &&
            (swb_set_q[i] == swb_set_q[j]) && (swb_way_q[i] == swb_way_q[j])) begin
          swb_dup_key = 1'b1;
        end
      end
    end
  end

  a_dc_swb_unique_key: assert property (@(posedge clk) disable iff (!rst_n)
    !swb_dup_key && !swb_empty_bmask)
    else $error("[SVA_DCACHE] SWB invariant failed: dup_key=%0b empty_bmask=%0b", swb_dup_key, swb_empty_bmask);

  // =========================================================================
  // 5. Fill / Response Handshake Integrity
  // =========================================================================
  a_dc_hold_consistent: assert property (@(posedge clk) disable iff (!rst_n)
    mshr_hold_valid_q |-> (mshr_valid_q[mshr_hold_id_q] && mshr_issued_q[mshr_hold_id_q] &&
                           !mshr_nofill_q[mshr_hold_id_q] && !mshr_discard_spec_q[mshr_hold_id_q]))
    else $error("[SVA_DCACHE] MSHR hold_id=%0d inconsistent with MSHR state", mshr_hold_id_q);

  a_dc_fill_done_valid: assert property (@(posedge clk) disable iff (!rst_n)
    fill_done |-> (fill_valid && s2f_valid && mshr_valid_q[fill_done_id]))
    else $error("[SVA_DCACHE] fill_done for invalid MSHR id=%0d or inactive fill", fill_done_id);

  a_dc_mshr_resp_no_orphan: assert property (@(posedge clk) disable iff (!rst_n)
    mshr_resp_valid |-> ((mshr_resp_id[7:MSHR_IDW] == '0) &&
                         mshr_valid_q[mshr_resp_id[MSHR_IDW-1:0]] &&
                         mshr_issued_q[mshr_resp_id[MSHR_IDW-1:0]]))
    else $error("[SVA_DCACHE] orphan MSHR fill response id=%0d (valid=%b issued=%b)",
                mshr_resp_id, mshr_valid_q, mshr_issued_q);

  a_dc_wb_resp_no_orphan: assert property (@(posedge clk) disable iff (!rst_n)
    wb_resp_valid |-> (wb_count_q != '0))
    else $error("[SVA_DCACHE] orphan WB response while WB empty");

  // ---- Functional coverage ----
  c_dc_syn_evict_dirty: cover property (@(posedge clk) disable iff (!rst_n) syn_is_dirty && wb_has_room);
  c_dc_fill_dirty_wb:   cover property (@(posedge clk) disable iff (!rst_n)
    fill_valid && fs_valid[fill_victim] && fs_dirty[fill_victim]);
  c_dc_mshr_full:       cover property (@(posedge clk) disable iff (!rst_n) mshr_free == '0);
  c_dc_wb_full:         cover property (@(posedge clk) disable iff (!rst_n) !wb_has_room);
  c_dc_swb_full:        cover property (@(posedge clk) disable iff (!rst_n) &swb_valid_q);
  c_dc_mshr_resp_hs:    cover property (@(posedge clk) disable iff (!rst_n) mshr_resp_valid && mshr_resp_ready);

endmodule

`endif
`default_nettype wire
