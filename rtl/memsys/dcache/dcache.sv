`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp RealDcache; MSHR.cpp MSHR; WriteBuffer.cpp WriteBuffer; MemSubsystem.cpp
// DCache domain top (64 KiB 4-way VIPT Scheme B + A1-v2 15-bit utag + Cycle-3 pure-FF Track-2 PA verify).
// Port adaptation and wiring only (docs/modules/dcache.md).
module dcache
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import ttg_sram_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  input  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr,
`ifdef VERILATOR
  input  sram_cfg_t            sram_cfg = DEFAULT_SRAM_CFG,
`else
  input  sram_cfg_t            sram_cfg,
`endif
  // routed LSU request (A1-v2: ZERO C1 DTLB! pa_known + 15-bit utag + utag_byp)
  input  logic                 ld_req_valid    [NLD],
  input  logic                 ld_req_pa_known [NLD],
  input  logic [PA_BITS-1:0]   ld_req_addr     [NLD],
  input  logic [31:0]          ld_req_id       [NLD],
  input  logic                 ld_req_replay   [NLD],
  input  logic [31:0]          ld_req_pc       [NLD],
  input  logic [38:0]          ld_req_va       [NLD],
  input  logic [UTAG_W-1:0]    ld_req_utag     [NLD],
  input  logic                 ld_req_utag_v   [NLD],
  input  logic                 ld_req_utag_byp [NLD],
  // A1-v2: Cycle-2 DTLB translation from LSU — latched STRICTLY at FF D-pins (ZERO comb path inside dcache!)
  input  logic [NLD-1:0]       dtlb2dc_ok,
  input  logic [PA_BITS-1:0]   dtlb2dc_pa      [NLD],
  input  logic [15:0]          dtlb2dc_eff_asid,
  input  logic                  st_req_valid  [NST],
  input  logic [PA_BITS-1:0]    st_req_addr   [NST],
  input  logic [1:0]            st_req_vcolor [NST],
  input  logic [UTAG_W-1:0]     st_req_utag   [NST],
  input  logic                  st_req_utag_v [NST],
  input  logic [LINE_BITS-1:0]  st_req_data   [NST],
  input  logic [LINE_BYTES-1:0] st_req_strb   [NST],
  input  logic [31:0]           st_req_id     [NST],
  input  logic [2:0]           icache_req,
  // Zihpm PMU 1-cycle registered L1D demand load hit/miss counts (0..4)
  output logic [2:0]           pmu_dc_ld_hit_q,
  output logic [2:0]           pmu_dc_ld_miss_q,
  // AXI inputs
  input  logic                 mshr_req_accepted,
  input  logic [7:0]           mshr_req_accepted_id,
  input  logic                 mshr_resp_valid,
  input  logic [7:0]           mshr_resp_id,
  input  logic [31:0]          mshr_resp_data [WORDS],
  input  logic                 wb_req_accepted,
  input  logic                 wb_resp_valid,
  // published Cycle-2 Track-1 & P3 probe response
  output logic                 ld_resp_valid     [NLD],
  output logic [DW-1:0]        ld_resp_data      [NLD],
  output logic [31:0]          ld_resp_id        [NLD],
  output logic                 ld_resp_retry     [NLD],
  output logic                 ld_resp_bconf     [NLD],
  output logic [1:0]           ld_resp_replay    [NLD],
  // A1-v2: Cycle-3 pure-FF Track-2 verification response -> mem_route -> LSU lp_l3
  output logic                 s3_resp_valid       [NLD],
  output logic [31:0]          s3_resp_id          [NLD],
  output logic [1:0]           s3_resp_replay      [NLD],
  output logic                 s3_resp_verify_fail [NLD],
  output logic                 s3_resp_utag_misp   [NLD],
  output logic                 s3_resp_wb_fwd      [NLD],
  output logic                 s3_resp_tlb_cancel  [NLD],
  // A1-v2: 1-cycle registered LSU WB / fr_word forward sideband + P3 probe dedicated WB bypass
  output logic                 wb_fwd_valid      [NLD],
  output logic [31:0]          wb_fwd_id         [NLD],
  output logic [DW-1:0]        wb_fwd_data       [NLD],
  output logic                 p3_wb_byp,
  output logic [DW-1:0]        p3_wb_data,
  output logic                 st_resp_valid  [NST],
  output logic [1:0]           st_resp_replay [NST],
  output logic [31:0]          st_resp_id     [NST],
  output logic                 ld_retry_busy  [NLD],
  output logic                 st_retry_busy  [NST],
  output logic                 mshr_fill,
  output logic [PA_BITS-1:0]   mshr_fill_addr,
  // Dirty eviction snoop & WB state -> mem_route (PTW/ICache race protection)
  output logic                 dirty_evict_valid,
  output logic [LINE_W-1:0]    dirty_evict_line,
  output logic [WB_N-1:0]      wb_valid_mask,
  output logic [LINE_W-1:0]    wb_line_addr   [WB_N],
  // AXI outputs
  output logic                 mshr_req_valid,
  output logic [PA_BITS-1:0]   mshr_req_addr,
  output logic [MSHR_IDW-1:0]  mshr_req_id,
  output logic [11:0]          mshr_req_pc_hash,
  output logic                 mshr_resp_ready,
  output logic [NLD-1:0]       pf_xq_v,
  output logic [38:0]          pf_xq_va       [NLD],
  output logic [NLD-1:0]       pf_xq_llc,
  input  logic [2:0]           pf_xq_pop,
  input  logic [NLD-1:0]       pf_xans_v,
  input  logic [LINE_W-1:0]    pf_xans_line   [NLD],
  input  logic [NLD-1:0]       pf_xans_llc,
  input  logic [1:0]           pf_xans_vcolor [NLD],
  input  logic [UTAG_W-1:0]    pf_xans_utag   [NLD],
  input  logic [NLD-1:0]       pf_xans_utag_v,
  output logic                 wb_req_valid,
  output logic [PA_BITS-1:0]   wb_req_addr,
  output logic [31:0]          wb_req_data    [WORDS],
  // Pure-FF direct-to-L2 prefetch sideband (Timely-Berti -> l2_cache ext_pf_q[32])
  output logic                 ext_pf_valid,
  output logic [LINE_W-1:0]    ext_pf_line,
  input  logic                 ext_pf_near_full
);

  // boundary 1-bit arrays <-> packed vectors
  logic [NLD-1:0] ld_req_v, ld_req_pak_v, ld_req_utv_v, ld_req_utb_v;
  logic [NLD-1:0] pub_ld_valid, pub_ld_retry, pub_ld_bconf, wb_fwd_v_w;
  logic [NLD-1:0] s3_v_w, s3_vfail_w, s3_umisp_w, s3_wbf_w, s3_tc_w;
  logic [NST-1:0] st_req_v, st_req_utv_v, pub_st_valid;
  logic [NSLOT-1:0] retry_busy;
  for (genvar i = 0; i < NLD; i++) begin : g_bnd_ld
    assign ld_req_v[i]            = ld_req_valid[i];
    assign ld_req_pak_v[i]        = ld_req_pa_known[i];
    assign ld_req_utv_v[i]        = ld_req_utag_v[i];
    assign ld_req_utb_v[i]        = ld_req_utag_byp[i];
    assign ld_resp_valid[i]       = pub_ld_valid[i];
    assign ld_resp_retry[i]       = pub_ld_retry[i];
    assign ld_resp_bconf[i]       = pub_ld_bconf[i];
    assign s3_resp_valid[i]       = s3_v_w[i];
    assign s3_resp_verify_fail[i] = s3_vfail_w[i];
    assign s3_resp_utag_misp[i]   = s3_umisp_w[i];
    assign s3_resp_wb_fwd[i]      = s3_wbf_w[i];
    assign s3_resp_tlb_cancel[i]  = s3_tc_w[i];
    assign wb_fwd_valid[i]        = wb_fwd_v_w[i];
  end
  for (genvar i = 0; i < NLD; i++) begin : g_bnd_rb_ld
    assign ld_retry_busy[i] = retry_busy[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_bnd_st
    assign st_retry_busy[i] = retry_busy[NLD+i];
    assign st_req_v[i]      = st_req_valid[i];
    assign st_req_utv_v[i]  = st_req_utag_v[i];
    assign st_resp_valid[i] = pub_st_valid[i];
  end

  // ------------------------------------------------------------ stage-1 registers
  logic [NSLOT-1:0]     slot_valid, slot_replayed, retry_issue, pend_valid;
  logic [NLD-1:0]       slot_pa_known, slot_utag_v, slot_utag_byp;
  logic [UTAG_W-1:0]    slot_utag [NLD];
  logic [PA_BITS-1:0]   slot_addr [NSLOT];
  logic [31:0]          slot_id [NSLOT];
  logic [1:0]            slot_st_vcolor [NST];
  logic [UTAG_W-1:0]     slot_st_utag   [NST];
  logic [NST-1:0]        slot_st_utag_v;
  logic [LINE_BITS-1:0]  slot_data [NST];
  logic [LINE_BYTES-1:0] slot_strb [NST];
  logic [2:0]           icache_req_s2;
  logic                 s2f_valid, s2f_dirty, s2f_pf, s2f_utag_v;
  logic [1:0]           s2f_vcolor;
  logic [UTAG_W-1:0]    s2f_utag;
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: simulation coverage only (dcache_cover)
  logic                 same_fill;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NLD-1:0]       slot_pf, slot_pf_llc, slot_perf_replay;
  logic [31:0]          slot_pc [NLD];
  logic [38:0]          slot_va [NLD];
  logic                 pf_head_valid, pf_head_llc, pf_head_utag_v, pf_taken, fr_pf, fr_utag_v, rel_event;
  logic [1:0]           pf_head_vcolor, fr_vcolor;
  logic [UTAG_W-1:0]    pf_head_utag, fr_utag;
  logic [LINE_W-1:0]    pf_head_line;
  logic [MSHR_IDW-1:0]  s2f_id;
  logic [LINE_W-1:0]    s2f_line;
  logic [LINE_BITS-1:0] s2f_data;
  probe_p2_t            probe_p2;
  syn_evict_t           probe_syn, syn_after_s2;
  logic [MSHR_N-1:0]    p2_clear_inflight;
  logic                 utag_rep_fire;
  utag_rep_t            utag_rep_q, utag_rep_new;

  // Cycle-2 pure-FF views (stores & P3 probe; ZERO DTLB in Cycle 2!)
  logic [NST-1:0]       st_granted;
  assign st_granted = slot_valid[NSLOT-1:NLD] & ~slot_replayed[NSLOT-1:NLD];

  logic [SET_W-1:0]     slot_set    [NSLOT];
  logic [SET_W-1:0]     ld_set      [NLD], st_set [NST];
  logic [WORD_W-1:0]    ld_word     [NLD];
  logic [LINE_W-1:0]    st_line     [NST];
  logic [PA_BITS-1:0]   ld_addr_ff  [NLD], st_addr [NST];
  logic [31:0]          ld_id_w     [NLD], st_id_w [NST];
  for (genvar i = 0; i < NLD; i++) begin : g_ldv
    assign ld_set[i]     = slot_va[i][OFF_W +: SET_W];
    assign slot_set[i]   = ld_set[i];
    assign ld_word[i]    = slot_va[i][SB_OFF +: WORD_W];
    assign ld_addr_ff[i] = slot_addr[i];
    assign ld_id_w[i]    = slot_id[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_stv
    assign st_line[i]      = slot_addr[NLD+i][PA_BITS-1:OFF_W];
    assign st_set[i]       = {slot_st_vcolor[i], slot_addr[NLD+i][OFF_W +: PAGE_SET_W]};
    assign slot_set[NLD+i] = st_set[i];
    assign st_addr[i]      = slot_addr[NLD+i];
    assign st_id_w[i]      = slot_id[NLD+i];
  end
  wire [SET_W-1:0] s2f_set = {s2f_vcolor, s2f_line[PAGE_SET_W-1:0]};

  // Dedicated Cycle-2 pure-FF P3 ICache/PTW probe lookup
  wire              p3_lookup_en   = (icache_req_s2 == 3'(NLD - 1)) && slot_valid[NLD-1] && !slot_replayed[NLD-1];
  wire [LINE_W-1:0] p3_lookup_line = ld_addr_ff[NLD-1][PA_BITS-1:OFF_W];
  wire [WORD_W-1:0] p3_lookup_word = ld_word[NLD-1];

  // ------------------------------------------------------------ Cycle-3 pure-FF s2s3_q views
  logic [NLD-1:0]       s3_lookup_en, s3_pf, s3_pf_llc, s3_lsu, s3_utag_v;
  logic [LINE_W-1:0]    s3_line   [NLD];
  logic [SET_W-1:0]     s3_set    [NLD];
  logic [WORD_W-1:0]    s3_word   [NLD];
  logic [1:0]           s3_vcolor [NLD];
  logic [UTAG_W-1:0]    s3_utag   [NLD];
  logic [31:0]          s3_id     [NLD];
  logic [31:0]          s3_pc     [NLD];
  logic [38:0]          s3_va     [NLD];

  // Unified NSLOT lookup views -> dcache_mshr (slots 0..NLD-1 from pure-FF C3 s2s3_q, slot NLD from pure-FF C2 st!)
  logic [NSLOT-1:0]     mshr_find_en, mshr_find_pf, mshr_utag_v_all;
  logic [LINE_W-1:0]    mshr_line_all   [NSLOT];
  logic [1:0]           mshr_vcolor_all [NSLOT];
  logic [UTAG_W-1:0]    mshr_utag_all   [NSLOT];
  assign mshr_find_en = {st_granted, s3_lookup_en};
  assign mshr_find_pf = {{NST{1'b0}}, s3_pf};
  for (genvar i = 0; i < NLD; i++) begin : g_ml
    assign mshr_line_all[i]   = s3_line[i];
    assign mshr_vcolor_all[i] = s3_vcolor[i];
    assign mshr_utag_all[i]   = s3_utag[i];
    assign mshr_utag_v_all[i] = s3_utag_v[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_ms
    assign mshr_line_all[NLD+i]   = st_line[i];
    assign mshr_vcolor_all[NLD+i] = slot_st_vcolor[i];
    assign mshr_utag_all[NLD+i]   = slot_st_utag[i];
    assign mshr_utag_v_all[NLD+i] = slot_st_utag_v[i];
  end

  // ------------------------------------------------------------ MSHR / WB / fill request
  logic [CNT_W-1:0]         mshr_free;
  logic [ST_POOL_CNT_W-1:0] mshr_st_pool_free;
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: simulation coverage only (dcache_cover)
  logic [CNT_W-1:0]     wb_free;
  /* verilator lint_on UNUSEDSIGNAL */
  logic                 wb_has_room;
  logic [NSLOT-1:0]     mshr_find_hit;
  logic                 p3_mshr_find_hit, p3_wb_byp_hit;
  logic [NST-1:0]       mshr_find_st_dirty;
  logic                 fr_valid, fr_dirty, frf_dirty;
  logic [MSHR_IDW-1:0]  fr_id;
  logic [LINE_W-1:0]    fr_line;
  logic [LINE_BITS-1:0] fr_data, frf_data;
  logic [MSHR_N-1:0]    mshr_valid_mask, mshr_probe_need_mask, wb_has_mask;
  logic [LINE_W-1:0]    mshr_line_addr [MSHR_N];
  logic [1:0]           mshr_vcolor    [MSHR_N];
  logic [NLD-1:0]       byp_hit, wb_fwd_en, wb_fwd_from_fr;
  logic [NST-1:0]       wb_mrg_ok, wb_mrg_busy;

  // ------------------------------------------------------------ arrays
  logic [SETS-1:0]             set_any_valid;
  logic [PROBE_PORTS-1:0]      probe_rd_en, probe_snap_valid;
  logic [SET_W-1:0]            probe_rd_set   [PROBE_PORTS];
  logic [SET_W-1:0]            probe_snap_set [PROBE_PORTS];
  logic [WAYS-1:0]             probe_snap_way_valid [PROBE_PORTS];
  logic [WAYS*TAG_W-1:0]       probe_snap_tag [PROBE_PORTS];
  logic [WAYS-1:0]             rd_valid [NSLOT];
  logic [WAYS-1:0]             rd_pf    [NSLOT];
  logic [WAYS-1:0]             ld_rd_pf [NLD], s3_live_pf [NLD];
  logic [WAYS-1:0]             ld_rd_uvalid [NLD];
  logic [NLD*WAYS*UTAG_W-1:0]  ld_rd_utag;
  logic [NSLOT*WAYS*TAG_W-1:0] rd_tag;
  logic [NLD*WAYS*DW-1:0]      ld_rd_data;
  logic [WAYS-1:0]             fs_valid, fs_dirty;
  logic [2:0]                  fs_plru;
  logic [TAG_W-1:0]            fs_tag   [WAYS];
  logic [LINE_BITS-1:0]        fs_line  [WAYS];
  logic [WAYS-1:0]             ld_rd_valid [NLD], st_rd_valid [NST];
  logic [NLD*WAYS*TAG_W-1:0]   ld_rd_tag;
  logic [NST*WAYS*TAG_W-1:0]   st_rd_tag;
  assign ld_rd_tag = rd_tag[NLD * WAYS * TAG_W - 1 : 0];
  assign st_rd_tag = rd_tag[NLD * WAYS * TAG_W +: NST * WAYS * TAG_W];
  for (genvar i = 0; i < NLD; i++) begin : g_rdl
    assign ld_rd_valid[i] = rd_valid[i];
    assign ld_rd_pf[i]    = rd_pf[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_rds
    assign st_rd_valid[i] = rd_valid[NLD+i];
  end

  // ------------------------------------------------------------ stage 2 & stage 3
  logic [NLD-1:0]       ld_mreq, ld_lu, s2ld_valid, s2ld_retry, s2ld_bconf, s2_fast_hit;
  logic [DW-1:0]        s2ld_data [NLD];
  logic [1:0]           s2ld_replay [NLD], ld_lu_way [NLD];
  logic [WAYS-1:0]      ld_utag_hit_oh [NLD];
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: SVA $onehot0 & soundness checks only (ifndef SYNTHESIS)
  logic [WAYS-1:0]      ld_lu_way_oh   [NLD];
  logic [WAYS-1:0]      ld_data_sel_oh [NLD];
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NLD-1:0]       ld_cand_alloc;
  logic [NST-1:0]       st_cand_alloc;
  logic [NLD-1:0]       pf_cand, pf_ok, acc_valid, acc_miss, acc_pf_hit, ld_dem_hit, pfc_en;
  logic [LINE_W-1:0]    acc_line [NLD];
  /* verilator lint_off UNUSEDSIGNAL */  // waiver: simulation coverage only (dcache_cover)
  logic [NLD-1:0]       ld_byp_and_hit;
  /* verilator lint_on UNUSEDSIGNAL */
  logic [NST-1:0]       st_mreq, st_pw, st_lu, st_mrg, s2st_valid;
  logic [1:0]           s2st_replay [NST], st_pw_way [NST];
  logic                 fill_valid, fill_dirty, fill_done, evict_valid;
  logic [1:0]           fill_victim, fill_way_tgt;
  logic [WAYS-1:0]      fill_way_oh, fill_clear_oh;
  logic [LINE_BITS-1:0] fill_data, evict_data, evict_data_swb;
  logic [MSHR_IDW-1:0]  fill_done_id;
  logic [LINE_W-1:0]    evict_line;
  logic                 syn_inval_en, syn_evict_swb_en;
  logic [SET_W-1:0]     syn_inval_set, syn_evict_swb_set;
  logic [1:0]           syn_inval_way, syn_evict_swb_way;
  logic                 probe_resp_valid, probe_resp_done, probe_resp_syn_dirty;
  logic [MSHR_IDW-1:0]  probe_resp_id;
  logic [1:0]           lu_way_w [NSLOT];
  for (genvar i = 0; i < NLD; i++) begin : g_lw
    assign lu_way_w[i] = ld_lu_way[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_sw
    assign lu_way_w[NLD+i] = st_pw_way[i];
  end

  logic [NSLOT-1:0]     s1_rd_en;
  logic [SET_W-1:0]     s1_rd_set [NSLOT];
  logic [NLD-1:0]       s1_ld_data_re;
  logic [SET_W-1:0]     s1_ld_data_set [NLD];
  logic [WBANK_W-1:0]   s1_rd_wbank [NLD];
  logic                 s1_fs_en, s1_fs_utag_re;
  logic [SET_W-1:0]     s1_fs_set;
  logic                 syn_blocks_banks;
  logic                 fill_occupies_bank;
  logic [WBANKS-1:0]    s1_rd_bank_busy;
  // SWB wires
  logic [WBANKS-1:0]    swb_preempt_mask;
  logic                 st_swb_full;
  logic [DW-1:0]        swb_ld_data [NLD][WAYS];
  logic [SBW-1:0]       swb_ld_strb [NLD][WAYS];
  logic [WBANKS-1:0]    swb_wr_en;
  logic [SET_W-1:0]     swb_wr_set  [WBANKS];
  logic [1:0]           swb_wr_way  [WBANKS];
  logic [DW-1:0]        swb_wr_data [WBANKS];
  logic [SBW-1:0]       swb_wr_strb [WBANKS];

  dcache_s1 u_s1 (
    .clk(clk), .rst_n(rst_n),
    .ld_req_valid(ld_req_v), .ld_req_pa_known(ld_req_pak_v), .ld_req_addr(ld_req_addr), .ld_req_id(ld_req_id),
    .ld_req_pc(ld_req_pc), .ld_req_va(ld_req_va),
    .ld_req_utag(ld_req_utag), .ld_req_utag_v(ld_req_utv_v), .ld_req_utag_byp(ld_req_utb_v),
    .st_req_valid(st_req_v), .st_req_addr(st_req_addr), .st_req_vcolor(st_req_vcolor),
    .st_req_utag(st_req_utag), .st_req_utag_v(st_req_utv_v),
    .st_req_data(st_req_data), .st_req_strb(st_req_strb), .st_req_id(st_req_id), .icache_req(icache_req),
    .ld_req_replay(ld_req_replay),
    .pf_head_valid(pf_head_valid), .pf_head_line(pf_head_line), .pf_head_llc(pf_head_llc),
    .pf_head_vcolor(pf_head_vcolor), .pf_head_utag(pf_head_utag), .pf_head_utag_v(pf_head_utag_v),
    .pf_taken(pf_taken),
    .slot_pf(slot_pf), .slot_pf_llc(slot_pf_llc), .slot_pc(slot_pc), .slot_va(slot_va),
    .slot_perf_replay(slot_perf_replay),
    .fr_pf(fr_pf), .fr_vcolor(fr_vcolor), .fr_utag(fr_utag), .fr_utag_v(fr_utag_v),
    .s2f_pf(s2f_pf), .s2f_vcolor(s2f_vcolor), .s2f_utag(s2f_utag), .s2f_utag_v(s2f_utag_v),
    .blocked(pend_valid),
    .fr_valid(fr_valid), .fr_line(fr_line), .fr_id(fr_id), .fr_dirty(frf_dirty), .fr_data(frf_data),
    .mshr_valid_mask(mshr_valid_mask), .mshr_probe_need_mask(mshr_probe_need_mask),
    .mshr_line_addr(mshr_line_addr), .mshr_vcolor(mshr_vcolor),
    .set_any_valid(set_any_valid),
    .s2_fill_valid(fill_valid), .syn_inval_en(syn_inval_en), .syn_inval_set(syn_inval_set),
    .syn_after_s2(syn_after_s2), .p2_clear_inflight(p2_clear_inflight),
    .dtlb2dc_ok(dtlb2dc_ok), .dtlb2dc_pa(dtlb2dc_pa), .utag_rep_new(utag_rep_new),
    .swb_preempt_mask(swb_preempt_mask), .st_swb_full(st_swb_full),
    .mrg_en(st_mrg), .mrg_data(slot_data), .mrg_strb(slot_strb),
    .slot_valid(slot_valid), .slot_pa_known(slot_pa_known), .slot_replayed(slot_replayed),
    .slot_addr(slot_addr), .slot_id(slot_id),
    .slot_utag(slot_utag), .slot_utag_v(slot_utag_v), .slot_utag_byp(slot_utag_byp),
    .slot_st_vcolor(slot_st_vcolor), .slot_st_utag(slot_st_utag), .slot_st_utag_v(slot_st_utag_v),
    .slot_data(slot_data), .slot_strb(slot_strb), .icache_req_s2(icache_req_s2),
    .retry_issue(retry_issue), .retry_busy(retry_busy),
    .s2f_valid(s2f_valid), .s2f_id(s2f_id), .s2f_dirty(s2f_dirty), .s2f_line(s2f_line), .s2f_data(s2f_data),
    .same_fill(same_fill),
    .probe_p2(probe_p2), .probe_syn(probe_syn),
    .s1_rd_en(s1_rd_en), .s1_rd_set(s1_rd_set), .s1_ld_data_re(s1_ld_data_re),
    .s1_ld_data_set(s1_ld_data_set), .s1_rd_wbank(s1_rd_wbank),
    .s1_fs_en(s1_fs_en), .s1_fs_utag_re(s1_fs_utag_re), .s1_fs_set(s1_fs_set),
    .probe_rd_en(probe_rd_en), .probe_rd_set(probe_rd_set),
    .utag_rep_fire_o(utag_rep_fire), .utag_rep_q_o(utag_rep_q),
    .syn_blocks_banks_o(syn_blocks_banks),
    .fill_occupies_bank_o(fill_occupies_bank), .s1_rd_bank_busy(s1_rd_bank_busy)
  );

  // Pure-FF eviction set/way mux (decoupled from u_tag_fs_sram syn_evict_swb_en tag compare!)
  wire [SET_W-1:0] swb_evict_set = (probe_syn.state == SYN_EVICT_S2) ? probe_syn.syn_set : s2f_set;
  wire [1:0]       swb_evict_way = (probe_syn.state == SYN_EVICT_S2) ? probe_syn.syn_way : fill_victim;

  dcache_swb u_swb (
    .clk(clk), .rst_n(rst_n),
    .fill_occupies_bank(fill_occupies_bank),
    .s1_rd_bank_busy(s1_rd_bank_busy),
    .s2_st_granted(st_granted),
    .preempt_mask(swb_preempt_mask),
    .st_swb_full(st_swb_full),
    .fill_valid(fill_valid),
    .fw_set(s2f_set),
    .fill_clear_oh(fill_clear_oh),
    .syn_evict_swb_en(syn_evict_swb_en),
    .syn_evict_swb_set(syn_evict_swb_set),
    .syn_evict_swb_way(syn_evict_swb_way),
    .st_pw(st_pw), .st_set(st_set), .st_way(st_pw_way),
    .st_data(slot_data), .st_strb(slot_strb),
    .ld_set(ld_set), .ld_word(ld_word),
    .ld_byp_data(swb_ld_data), .ld_byp_strb(swb_ld_strb),
    .fs_set(swb_evict_set), .fs_victim(swb_evict_way),
    .fs_evict_in(evict_data), .fs_evict_out(evict_data_swb),
    .wr_en(swb_wr_en), .wr_set(swb_wr_set), .wr_way(swb_wr_way),
    .wr_data(swb_wr_data), .wr_strb(swb_wr_strb)
  );

  wire [SET_W-1:0] arr_fs_set = (probe_syn.state == SYN_EVICT_S2) ? probe_syn.syn_set : s2f_set;

  dcache_arr u_arr (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr), .sram_cfg(sram_cfg),
    .s1_rd_en(s1_rd_en), .s1_rd_set(s1_rd_set), .s1_ld_data_re(s1_ld_data_re),
    .s1_ld_data_set(s1_ld_data_set), .s1_rd_wbank(s1_rd_wbank),
    .s1_fs_en(s1_fs_en), .s1_fs_utag_re(s1_fs_utag_re), .s1_fs_set(s1_fs_set),
    .probe_rd_en(probe_rd_en), .probe_rd_set(probe_rd_set),
    .set_any_valid(set_any_valid),
    .probe_snap_valid(probe_snap_valid), .probe_snap_set(probe_snap_set),
    .probe_snap_way_valid(probe_snap_way_valid), .probe_snap_tag(probe_snap_tag),
    .rd_set(slot_set), .s3_set(s3_set), .ld_rd_wbank(ld_word),
    .rd_valid(rd_valid), .rd_pf(rd_pf), .s3_live_pf(s3_live_pf),
    .rd_tag(rd_tag), .rd_data(ld_rd_data),
    .ld_rd_uvalid(ld_rd_uvalid), .ld_rd_utag(ld_rd_utag),
    .fs_set(arr_fs_set), .fs_valid(fs_valid), .fs_dirty(fs_dirty), .fs_plru(fs_plru),
    .fs_tag(fs_tag), .fs_line(fs_line),
    .pfc_en(pfc_en), .pfc_way(ld_lu_way),
    .st_dirty_en(st_pw), .st_dirty_set(st_set), .st_dirty_way(st_pw_way),
    .lu_en({st_lu, ld_lu}), .lu_way(lu_way_w),
    .swb_wr_en(swb_wr_en), .swb_wr_set(swb_wr_set), .swb_wr_way(swb_wr_way),
    .swb_wr_data(swb_wr_data), .swb_wr_strb(swb_wr_strb),
    .syn_inval_en(syn_inval_en), .syn_inval_set(syn_inval_set), .syn_inval_way(syn_inval_way),
    .fw_en(fill_valid), .fw_set(s2f_set), .fw_way(fill_way_tgt), .fw_way_oh(fill_way_oh),
    .fw_tag(s2f_line[LINE_W-1 -: TAG_W]), .fw_utag(s2f_utag), .fw_utag_v(s2f_utag_v),
    .fw_dirty(fill_dirty), .fw_pf(s2f_pf), .fw_data(fill_data),
    .utag_rep_fire(utag_rep_fire), .utag_rep(utag_rep_q)
  );

  // Cycle-2 Track 1 (Fast 3c utag hit + Data/SWB mux) & P3 probe
  dcache_s2_ld u_ld (
    .slot_valid(slot_valid[NLD-1:0]), .slot_replayed(slot_replayed[NLD-1:0]),
    .slot_pf(slot_pf), .slot_utag(slot_utag), .slot_utag_v(slot_utag_v), .slot_utag_byp(slot_utag_byp),
    .slot_addr_ff(ld_addr_ff),
    .s2f_valid(s2f_valid), .s2f_line(s2f_line), .fr_valid(fr_valid), .fr_line(fr_line),
    .icache_req_s2(icache_req_s2),
    .rd_valid(ld_rd_valid), .rd_tag(ld_rd_tag),
    .rd_uvalid(ld_rd_uvalid), .rd_utag(ld_rd_utag), .rd_data(ld_rd_data),
    .swb_byp_data(swb_ld_data), .swb_byp_strb(swb_ld_strb),
    .p3_byp_valid(p3_wb_byp_hit), .p3_find_hit(p3_mshr_find_hit),
    .resp_valid(s2ld_valid), .resp_data(s2ld_data), .resp_retry(s2ld_retry), .resp_bconf(s2ld_bconf),
    .resp_replay(s2ld_replay), .p3_wb_byp(p3_wb_byp),
    .fast_hit_o(s2_fast_hit), .utag_hit_oh_o(ld_utag_hit_oh), .data_sel_oh_o(ld_data_sel_oh)
  );

  // Cycle-3 Track 2 (100% Pure-FF PA verify + WB/fr_word fwd + MSHR alloc + PLRU + PF + utag repair)
  dcache_s3_ld u_s3_ld (
    .clk(clk), .rst_n(rst_n),
    .c2_slot_valid(slot_valid[NLD-1:0]), .c2_slot_replayed(slot_replayed[NLD-1:0]),
    .c2_retry_issue(retry_issue[NLD-1:0]), .c2_slot_pf(slot_pf), .c2_slot_pf_llc(slot_pf_llc),
    .c2_slot_perf_replay(slot_perf_replay), .c2_slot_pa_known(slot_pa_known),
    .c2_slot_addr_ff(ld_addr_ff), .c2_slot_id(ld_id_w), .c2_slot_pc(slot_pc), .c2_slot_va(slot_va),
    .c2_slot_utag(slot_utag), .c2_slot_utag_v(slot_utag_v), .c2_slot_utag_byp(slot_utag_byp),
    .c2_icache_req_s2(icache_req_s2), .c2_fast_hit(s2_fast_hit), .c2_utag_hit_oh(ld_utag_hit_oh),
    .c2_rd_valid(ld_rd_valid), .c2_rd_pf(ld_rd_pf), .c2_rd_tag(ld_rd_tag),
    .dtlb2dc_ok(dtlb2dc_ok), .dtlb2dc_pa(dtlb2dc_pa),
    .c2_fill_valid(fill_valid), .c2_fill_line(s2f_line),
    .s3_live_pf(s3_live_pf),
    .s2f_valid(s2f_valid), .s2f_line(s2f_line), .fr_valid(fr_valid), .fr_line(fr_line),
    .byp_valid(byp_hit), .find_hit(mshr_find_hit[NLD-1:0]),
    .free_in(mshr_free), .st_cand_in(st_cand_alloc),
    .s3_lookup_en(s3_lookup_en), .s3_pf_o(s3_pf), .s3_pf_llc_o(s3_pf_llc), .s3_lsu_o(s3_lsu),
    .s3_line_o(s3_line), .s3_set_o(s3_set), .s3_word_o(s3_word), .s3_vcolor_o(s3_vcolor),
    .s3_utag_o(s3_utag), .s3_utag_v_o(s3_utag_v),
    .s3_id_o(s3_id), .s3_pc_o(s3_pc), .s3_va_o(s3_va),
    .s3_resp_valid(s3_v_w), .s3_resp_id(s3_resp_id), .s3_resp_replay(s3_resp_replay),
    .s3_resp_verify_fail(s3_vfail_w), .s3_resp_utag_misp(s3_umisp_w),
    .s3_resp_wb_fwd(s3_wbf_w), .s3_resp_tlb_cancel(s3_tc_w),
    .wb_fwd_en(wb_fwd_en), .wb_fwd_from_fr(wb_fwd_from_fr), .utag_rep_new(utag_rep_new),
    .mreq_en(ld_mreq), .lu_en(ld_lu), .lu_way(ld_lu_way), .lu_way_oh(ld_lu_way_oh),
    .cand_out(ld_cand_alloc), .byp_and_hit(ld_byp_and_hit),
    .pf_cand(pf_cand), .acc_valid(acc_valid), .acc_line(acc_line),
    .acc_miss(acc_miss), .acc_pf_hit(acc_pf_hit), .dem_hit(ld_dem_hit), .pfc_en(pfc_en)
  );

  // Store ports (MSHR priority 0 — decoupled from loads!)
  dcache_s2_st u_st (
    .slot_valid(slot_valid[NSLOT-1:NLD]), .slot_replayed(slot_replayed[NSLOT-1:NLD]), .slot_addr(st_addr),
    .retry_issue(retry_issue[NSLOT-1:NLD]),
    .rd_valid(st_rd_valid), .rd_tag(st_rd_tag), .wb_mrg_ok(wb_mrg_ok), .wb_mrg_busy(wb_mrg_busy),
    .find_hit(mshr_find_hit[NSLOT-1:NLD]), .find_st_dirty(mshr_find_st_dirty),
    .free_in(mshr_free), .st_pool_free_in(mshr_st_pool_free),
    .syn_blocks_banks(syn_blocks_banks),
    .fr_valid(fr_valid), .fr_line(fr_line),
    .resp_valid(s2st_valid), .resp_replay(s2st_replay), .mreq_en(st_mreq), .pw_en(st_pw), .pw_way(st_pw_way),
    .lu_en(st_lu), .mrg_en(st_mrg), .cand_out(st_cand_alloc)
  );

  dcache_s2_fill u_fill (
    .s2f_valid(s2f_valid), .s2f_id(s2f_id), .s2f_dirty(s2f_dirty), .s2f_line(s2f_line), .s2f_data(s2f_data),
    .fs_valid(fs_valid), .fs_dirty(fs_dirty), .fs_tag(fs_tag), .fs_line(fs_line), .fs_plru(fs_plru),
    .wb_has_room(wb_has_room),
    .probe_p2(probe_p2), .probe_syn(probe_syn),
    .probe_snap_valid(probe_snap_valid), .probe_snap_set(probe_snap_set),
    .probe_snap_way_valid(probe_snap_way_valid), .probe_snap_tag(probe_snap_tag),
    .mshr_valid_mask(mshr_valid_mask), .mshr_line_addr(mshr_line_addr),
    .wb_valid_mask(wb_valid_mask), .wb_line_addr(wb_line_addr),
    .fill_valid(fill_valid), .fill_victim(fill_victim), .fill_way_tgt(fill_way_tgt),
    .fill_way_oh(fill_way_oh), .fill_clear_oh(fill_clear_oh), .fill_dirty(fill_dirty),
    .fill_data(fill_data), .fill_done(fill_done), .fill_done_id(fill_done_id),
    .evict_valid(evict_valid), .evict_line(evict_line), .evict_data(evict_data),
    .syn_inval_en(syn_inval_en), .syn_inval_set(syn_inval_set), .syn_inval_way(syn_inval_way),
    .syn_evict_swb_en(syn_evict_swb_en), .syn_evict_swb_set(syn_evict_swb_set), .syn_evict_swb_way(syn_evict_swb_way),
    .probe_resp_valid(probe_resp_valid), .probe_resp_id(probe_resp_id),
    .probe_resp_done(probe_resp_done), .probe_resp_syn_dirty(probe_resp_syn_dirty),
    .dirty_evict_valid(dirty_evict_valid), .dirty_evict_line(dirty_evict_line),
    .wb_has_mask(wb_has_mask),
    .syn_after_s2(syn_after_s2), .p2_clear_inflight(p2_clear_inflight)
  );

  // ------------------------------------------------------------ prefetcher (driven by C3 pure-FF s2s3_q!)
  logic [$clog2(NSLOT + 1)-1:0] dem_cand_cnt;
  logic                         s2_pf_alloc_v;
  logic [LINE_W-1:0]            s2_pf_alloc_line;
  ttg_popcount #(.N(NSLOT)) u_dem_cnt (.bits({st_cand_alloc, ld_cand_alloc}), .count(dem_cand_cnt));
  assign pf_ok         = pf_cand & {NLD{(CNT_W'(dem_cand_cnt) < mshr_free)}};
  assign s2_pf_alloc_v = |(pf_ok & ~s3_pf_llc);
  ttg_onehot_mux #(.N(NLD), .W(LINE_W)) u_pf_alloc_ln (.sel(s3_pf), .data(s3_line), .out(s2_pf_alloc_line));
  dcache_pf u_pf (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr), .sram_cfg(sram_cfg),
    .head_valid(pf_head_valid), .head_line(pf_head_line), .head_llc(pf_head_llc),
    .head_vcolor(pf_head_vcolor), .head_utag(pf_head_utag), .head_utag_v(pf_head_utag_v),
    .head_taken(pf_taken),
    .eff_asid(dtlb2dc_eff_asid),
    .s2_pf_alloc_v(s2_pf_alloc_v), .s2_pf_alloc_line(s2_pf_alloc_line),
    .ext_pf_valid(ext_pf_valid), .ext_pf_line(ext_pf_line), .ext_pf_near_full(ext_pf_near_full),
    .fill_valid(fill_valid), .fill_line(s2f_line), .fill_is_pf(s2f_pf),
    .acc_valid(acc_valid), .acc_line(acc_line), .acc_pc(s3_pc), .acc_va(s3_va),
    .acc_miss(acc_miss), .acc_pf_hit(acc_pf_hit),
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop,
    .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v
  );

  // ------------------------------------------------------------ MSHR (100% pure-FF inputs — ZERO DTLB!)
  logic [LINE_BITS-1:0] mshr_resp_line;
  logic [LINE_W-1:0]    mshr_ax_line;
  logic [11:0]          mshr_slot_pch [NSLOT];
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      mshr_slot_pch[i] = (ld_mreq[i] && s3_lsu[i])
          ? (s3_pc[i][12:1] ^ s3_pc[i][24:13] ^ {1'b0, s3_pc[i][31:21]})
          : 12'd0;
    end
    for (int i = NLD; i < NSLOT; i++) mshr_slot_pch[i] = 12'd0;
  end
  for (genvar w = 0; w < WORDS; w++) begin : g_rsp
    assign mshr_resp_line[32*w +: 32] = mshr_resp_data[w];
  end
  dcache_mshr u_mshr (
    .clk(clk), .rst_n(rst_n),
    .ax_req_accepted(mshr_req_accepted), .ax_req_accepted_id(mshr_req_accepted_id),
    .ax_resp_valid(mshr_resp_valid), .ax_resp_id(mshr_resp_id), .ax_resp_data(mshr_resp_line),
    .find_en(mshr_find_en), .find_pf(mshr_find_pf), .find_line(mshr_line_all), .find_vcolor(mshr_vcolor_all),
    .find_utag(mshr_utag_all), .find_utag_v(mshr_utag_v_all),
    .req_valid({st_mreq, ld_mreq | pf_ok}), .req_pf({{NST{1'b0}}, s3_pf}),
    .req_nofill({{NST{1'b0}}, s3_pf_llc & s3_pf}),
    .req_line(mshr_line_all), .req_vcolor(mshr_vcolor_all),
    .req_utag(mshr_utag_all), .req_utag_v(mshr_utag_v_all),
    .req_pc_hash(mshr_slot_pch),
    .req_data(slot_data), .req_strb(slot_strb),
    .fill_done(fill_done), .fill_id(fill_done_id),
    .probe_valid(probe_resp_valid), .probe_id(probe_resp_id),
    .probe_done_in(probe_resp_done), .probe_syn_dirty(probe_resp_syn_dirty),
    .dirty_evict_valid(dirty_evict_valid), .dirty_evict_line(dirty_evict_line),
    .wb_has_mask(wb_has_mask),
    .p3_find_en(p3_lookup_en), .p3_find_line(p3_lookup_line),
    .free(mshr_free), .st_pool_free(mshr_st_pool_free), .find_hit(mshr_find_hit),
    .find_st_dirty(mshr_find_st_dirty), .p3_find_hit(p3_mshr_find_hit),
    .release_event(rel_event),
    .fr_valid(fr_valid), .fr_pf(fr_pf), .fr_id(fr_id), .fr_line(fr_line), .fr_vcolor(fr_vcolor),
    .fr_utag(fr_utag), .fr_utag_v(fr_utag_v),
    .fr_dirty(fr_dirty), .fr_data(fr_data),
    .mshr_valid_mask(mshr_valid_mask), .mshr_probe_need_mask(mshr_probe_need_mask),
    .mshr_line_addr(mshr_line_addr), .mshr_vcolor(mshr_vcolor),
    .ax_req_valid(mshr_req_valid), .ax_req_line(mshr_ax_line), .ax_req_id(mshr_req_id),
    .ax_req_pc_hash(mshr_req_pc_hash),
    .ax_resp_ready(mshr_resp_ready)
  );
  assign mshr_req_addr = {mshr_ax_line, {OFF_W{1'b0}}};

  // ------------------------------------------------------------ WriteBuffer (100% pure-FF inputs — ZERO DTLB!)
  logic [LINE_W-1:0]    wb_ax_line;
  logic [LINE_BITS-1:0] wb_ax_data;

  dcache_wb u_wb (
    .clk(clk), .rst_n(rst_n),
    .ax_req_accepted(wb_req_accepted), .ax_resp_valid(wb_resp_valid),
    .byp_en(s3_lookup_en), .byp_line(s3_line), .byp_word(s3_word),
    .wb_fwd_en(wb_fwd_en), .wb_fwd_from_fr(wb_fwd_from_fr), .wb_fwd_id_in(s3_id),
    .fr_data(fr_data),
    .p3_byp_en(p3_lookup_en), .p3_byp_line(p3_lookup_line), .p3_byp_word(p3_lookup_word),
    .mrg_en(st_granted & ~mshr_find_hit[NSLOT-1:NLD]),
    .mrg_line(st_line), .mrg_data(slot_data),
    .mrg_strb(slot_strb),
    .push_valid(evict_valid), .push_line(evict_line), .push_data(evict_data_swb),
    .free(wb_free), .has_room(wb_has_room), .wb_valid_mask(wb_valid_mask), .wb_line_addr(wb_line_addr),
    .byp_hit(byp_hit), .p3_byp_hit(p3_wb_byp_hit), .p3_byp_data(p3_wb_data),
    .wb_fwd_valid(wb_fwd_v_w), .wb_fwd_id(wb_fwd_id), .wb_fwd_data(wb_fwd_data),
    .mrg_ok(wb_mrg_ok), .mrg_busy(wb_mrg_busy),
    .ax_req_valid(wb_req_valid), .ax_req_line(wb_ax_line), .ax_req_data(wb_ax_data)
  );
  assign wb_req_addr = {wb_ax_line, {OFF_W{1'b0}}};
  for (genvar w = 0; w < WORDS; w++) begin : g_wbd
    assign wb_req_data[w] = wb_ax_data[32*w +: 32];
  end

  // ------------------------------------------------------------ response publish
  logic [LINE_W-1:0] pub_fill_line;
  dcache_resp u_resp (
    .clk(clk), .rst_n(rst_n),
    .ld_valid(s2ld_valid), .ld_data(s2ld_data), .ld_id(ld_id_w),
    .ld_retry(s2ld_retry), .ld_bconf(s2ld_bconf), .ld_replay(s2ld_replay),
    .st_valid(s2st_valid), .st_replay(s2st_replay), .st_id(st_id_w),
    .fill_valid(fill_valid), .rel_event(rel_event), .fill_line(s2f_line),
    .slot_addr(slot_addr),
    .fr_valid(fr_valid), .fr_line(fr_line), .fr_dirty(fr_dirty), .fr_data(fr_data),
    .frf_dirty(frf_dirty), .frf_data(frf_data), .pend_valid(pend_valid),
    .pub_ld_valid(pub_ld_valid), .pub_ld_data(ld_resp_data), .pub_ld_id(ld_resp_id),
    .pub_ld_retry(pub_ld_retry), .pub_ld_bconf(pub_ld_bconf), .pub_ld_replay(ld_resp_replay),
    .pub_st_valid(pub_st_valid), .pub_st_replay(st_resp_replay), .pub_st_id(st_resp_id),
    .pub_fill(mshr_fill), .pub_fill_line(pub_fill_line)
  );
  assign mshr_fill_addr = {pub_fill_line, {OFF_W{1'b0}}};

  // 1-cycle registered L1D demand load hit/miss counts for Zihpm/Sscofpmf PMU
  logic [2:0] dc_ld_hit_d, dc_ld_miss_d;
  ttg_popcount #(.N(NLD)) u_pmu_dc_hit  (.bits(ld_dem_hit), .count(dc_ld_hit_d));
  ttg_popcount #(.N(NLD)) u_pmu_dc_miss (.bits(acc_miss),   .count(dc_ld_miss_d));
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      pmu_dc_ld_hit_q  <= 3'd0;
      pmu_dc_ld_miss_q <= 3'd0;
    end else begin
      pmu_dc_ld_hit_q  <= dc_ld_hit_d;
      pmu_dc_ld_miss_q <= dc_ld_miss_d;
    end
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    !(s2f_valid && (probe_syn.state == SYN_EVICT_S2)));
  assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(slot_pf) && $onehot0(s3_pf) && $onehot0(pf_ok));
  for (genvar i = 0; i < NLD; i++) begin : g_sva_ld_oh
    // Capture Cycle-2 Track-1 data_sel_oh for 1-cycle delayed soundness check against Cycle-3 PA hit!
    logic [WAYS-1:0] prev_data_sel_oh_q;
    always_ff @(posedge clk) begin
      if (!rst_n) prev_data_sel_oh_q <= '0;
      else        prev_data_sel_oh_q <= ld_data_sel_oh[i];
    end
    assert property (@(posedge clk) disable iff (!rst_n)
      !s3_lookup_en[i] || $onehot0(ld_lu_way_oh[i]));
    assert property (@(posedge clk) disable iff (!rst_n)
      !(slot_valid[i] && !slot_replayed[i] && !slot_pf[i]) || $onehot0(ld_utag_hit_oh[i]))
      else $error("[dcache] port %0d: utag_hit_oh not onehot0 (%b)!", i, ld_utag_hit_oh[i]);
    // A1-v2 soundness: whenever Cycle-3 confirms !verify_fail, Cycle-2 Track-1 data_sel_oh MUST equal C3 PA hit way!
    assert property (@(posedge clk) disable iff (!rst_n)
      (s3_v_w[i] && !s3_vfail_w[i]) |-> (prev_data_sel_oh_q == ld_lu_way_oh[i]))
      else $error("[dcache] port %0d: C2 Track-1 data_sel_oh (%b) != C3 verified PA way (%b)!",
                  i, prev_data_sel_oh_q, ld_lu_way_oh[i]);
    // Cancelled !dtlb_ok C3 load must never alloc MSHR, touch PLRU, clear pf, or wb_fwd
    assert property (@(posedge clk) disable iff (!rst_n)
      (s3_v_w[i] && s3_tc_w[i])
      |-> (!ld_mreq[i] && !ld_lu[i] && !pfc_en[i] && !wb_fwd_en[i]))
      else $error("[dcache] port %0d: C3 tlb_cancel load leaked side effects!", i);
    // slot_utag_byp requires pure-FF slot_pa_known
    assert property (@(posedge clk) disable iff (!rst_n)
      (slot_valid[i] && !slot_pf[i] && slot_utag_byp[i]) |-> slot_pa_known[i])
      else $error("[dcache] port %0d: slot_utag_byp=1 without slot_pa_known=1!", i);
  end
  dcache_cover u_cover (
    .clk(clk), .rst_n(rst_n), .mshr_free(mshr_free), .wb_free(wb_free),
    .slot_valid(slot_valid), .slot_replayed(slot_replayed), .slot_addr(slot_addr), .retry_issue(retry_issue),
    .pend_valid(pend_valid), .s2f_valid(s2f_valid), .same_fill(same_fill), .fill_valid(fill_valid),
    .evict_valid(evict_valid),
    .byp_hit(byp_hit), .wb_mrg_ok(wb_mrg_ok), .wb_mrg_busy(wb_mrg_busy), .mshr_find_hit(mshr_find_hit),
    .ld_mreq(ld_mreq), .st_mreq(st_mreq), .st_mrg(st_mrg),
    .s2ld_valid(s2ld_valid), .s2ld_replay(s2ld_replay), .s2st_valid(s2st_valid), .s2st_replay(s2st_replay),
    .ld_lu(ld_lu), .ld_byp_and_hit(ld_byp_and_hit), .st_pw(st_pw), .mshr_req_valid(mshr_req_valid),
    .mshr_resp_valid(mshr_resp_valid),
    .wb_req_valid(wb_req_valid), .wb_resp_valid(wb_resp_valid), .fr_valid(fr_valid)
  );
`endif

endmodule
`default_nettype wire
