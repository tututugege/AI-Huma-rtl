`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage1_comb / seq (VIPT Scheme B P0/P1 + SYN_EVICT + VA[13:3] S1)
// Stage 1:
// - VIPT load S1 indexing uses VA[13:6] (set) and VA[5:3] (word bank) directly, decoupled from DTLB.
// - Bank priority: fill/syn_evict (all 8 banks) > SWB preempt > P3 coherence probe >
//   load retry > load > store retry > store.
// - 3-stage pure-registered 3-Color Tag Probe (P0 pre-arb/empty-set skip -> P1 burst read on idle
//   {fs, st0, st1} Tag SRAMs -> P2 compare in dcache_s2_fill) + independent pure-FF SYN_EVICT_S1/S2 FSM.
module dcache_s1
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  // routed LSU request of this tick
  input  logic [NLD-1:0]       ld_req_valid,
  input  logic [NLD-1:0]       ld_req_tlb_ok,
  input  logic [PA_BITS-1:0]   ld_req_addr  [NLD],
  input  logic [31:0]          ld_req_id    [NLD],
  input  logic                 ld_req_replay [NLD],
  input  logic [31:0]          ld_req_pc     [NLD],
  input  logic [38:0]          ld_req_va     [NLD],
  input  logic [NST-1:0]        st_req_valid,
  input  logic [PA_BITS-1:0]    st_req_addr   [NST],
  input  logic [1:0]            st_req_vcolor [NST],
  input  logic [LINE_BITS-1:0]  st_req_data   [NST],
  input  logic [LINE_BYTES-1:0] st_req_strb   [NST],
  input  logic [31:0]           st_req_id     [NST],
  input  logic [2:0]           icache_req,
  // prefetch tag-probe candidate (FIFO head of dcache_pf)
  input  logic                 pf_head_valid,
  input  logic [LINE_W-1:0]    pf_head_line,
  input  logic                 pf_head_llc,
  input  logic [1:0]           pf_head_vcolor,
  output logic                 pf_taken,
  // a response of this port is still waiting in the latch (dcache_resp)
  input  logic [NSLOT-1:0]     blocked,
  // fill request seen this tick (after response forwarding merged pending stores)
  input  logic                 fr_valid,
  input  logic [LINE_W-1:0]    fr_line,
  input  logic [MSHR_IDW-1:0]  fr_id,
  input  logic                 fr_dirty,
  input  logic                 fr_pf,
  input  logic [1:0]           fr_vcolor,
  input  logic [LINE_BITS-1:0] fr_data,
  // MSHR probe-need metadata (Phase A pure FF)
  input  logic [MSHR_N-1:0]    mshr_valid_mask,
  input  logic [MSHR_N-1:0]    mshr_probe_need_mask,
  input  logic [LINE_W-1:0]    mshr_line_addr [MSHR_N],
  input  logic [1:0]           mshr_vcolor    [MSHR_N],
  // Array valid summary (pure FF) for Stage P0 empty-set pre-skip
  input  logic [SETS-1:0]      set_any_valid,
  // Stage-2 results of this tick (P2 outputs ONLY feed next-cycle FF D-pins!)
  input  logic                 s2_fill_valid,
  input  syn_evict_t           syn_after_s2,
  input  logic [MSHR_N-1:0]    p2_clear_inflight,
  // SWB preemption & store backpressure (purely from registered SWB state)
  input  logic [WBANKS-1:0]    swb_preempt_mask,
  input  logic                 st_swb_full,
  // stores merged into the incoming fill (applied to the snapshot)
  input  logic [NST-1:0]        mrg_en,
  input  logic [LINE_BITS-1:0]  mrg_data      [NST],
  input  logic [LINE_BYTES-1:0] mrg_strb      [NST],
  // ---- stage-1 registers seen by stage 2 / arrays / WB+MSHR lookups ----
  output logic [NSLOT-1:0]      slot_valid,
  output logic [NLD-1:0]        slot_tlb_ok,
  output logic [NSLOT-1:0]      slot_replayed,
  output logic [PA_BITS-1:0]    slot_addr     [NSLOT],
  output logic [31:0]           slot_id       [NSLOT],
  output logic [1:0]            slot_st_vcolor [NST],
  output logic [LINE_BITS-1:0]  slot_data     [NST],
  output logic [LINE_BYTES-1:0] slot_strb     [NST],
  output logic [2:0]           icache_req_s2,
  output logic [NLD-1:0]       slot_pf,
  output logic [NLD-1:0]       slot_pf_llc,
  output logic [31:0]          slot_pc      [NLD],
  output logic [38:0]          slot_va      [NLD],
  output logic [NLD-1:0]       slot_perf_replay,
  output logic [NSLOT-1:0]     retry_issue,
  output logic [NSLOT-1:0]     retry_busy,
  output logic                 s2f_valid,
  output logic [MSHR_IDW-1:0]  s2f_id,
  output logic                 s2f_dirty,
  output logic                 s2f_pf,
  output logic [1:0]           s2f_vcolor,
  output logic [LINE_W-1:0]    s2f_line,
  output logic [LINE_BITS-1:0] s2f_data,
  output logic                 same_fill,
  // ---- Probe pipeline registers seen by dcache_s2_fill ----
  output probe_p2_t            probe_p2,
  output syn_evict_t           probe_syn,
  // ---- next-cycle synchronous SRAM read launch (S1 -> S2 edge) ----
  output logic [NSLOT-1:0]     s1_rd_en,
  output logic [SET_W-1:0]     s1_rd_set    [NSLOT],
  output logic [NLD-1:0]       s1_ld_data_re,
  output logic [WBANK_W-1:0]   s1_rd_wbank  [NLD],
  output logic                 s1_fs_en,
  output logic [SET_W-1:0]     s1_fs_set,
  output logic [PROBE_PORTS-1:0] probe_rd_en,
  output logic [SET_W-1:0]       probe_rd_set [PROBE_PORTS],
  output logic                 syn_blocks_banks_o,
  output logic                 fill_occupies_bank_o,
  output logic [WBANKS-1:0]    s1_rd_bank_busy
);

  typedef struct packed {
    logic                valid;
    logic [MSHR_IDW-1:0] mshr_id;
    logic [LINE_W-1:0]   pa_line;
    logic [1:0]          target_vcolor;
    logic [3:0]          tried_mask;
    logic                skip_sram;
  } probe_p0_t;

  // ------------------------------------------------------------------ state
  logic [NSLOT-1:0] slot_valid_q, slot_replayed_q;
  logic [NLD-1:0]   slot_tlb_ok_q;
  logic [PA_BITS-1:0] slot_addr_q [NSLOT];
  logic [31:0]      slot_id_q   [NSLOT];
  logic [1:0]            slot_st_vcolor_q [NST];
  logic [LINE_BITS-1:0]  slot_data_q [NST];
  logic [LINE_BYTES-1:0] slot_strb_q [NST];
  logic [2:0]       icache_req_r_q;
  logic             s2f_valid_q, s2f_dirty_q, s2f_pf_q;
  logic [1:0]       s2f_vcolor_q;
  logic [NLD-1:0]   slot_pf_q, slot_pfllc_q, slot_prep_q;
  logic [31:0]      slot_pc_q [NLD];
  logic [38:0]      slot_va_q [NLD];
  logic [MSHR_IDW-1:0]  s2f_id_q;
  logic [LINE_W-1:0]    s2f_line_q;
  logic [LINE_BITS-1:0] s2f_data_q;
  // hidden retry latches (one per port)
  logic [NSLOT-1:0] rty_valid_q;
  logic [PA_BITS-1:0] rty_addr_q [NSLOT];
  logic [31:0]      rty_id_q   [NSLOT];
  logic [31:0]      rty_pc_q   [NLD];
  logic [38:0]      rty_va_q   [NLD];
  logic [1:0]            rty_st_vcolor_q [NST];
  logic [LINE_BITS-1:0]  rty_data_q [NST];
  logic [LINE_BYTES-1:0] rty_strb_q [NST];
  // 3-Stage Probe & Synonym Evict FSM registers
  probe_p0_t        probe_p0_q;
  probe_p2_t        probe_p2_q;
  syn_evict_t       probe_syn_q;
  logic [MSHR_N-1:0] probe_inflight_q;

  assign retry_busy       = rty_valid_q;
  assign slot_valid       = slot_valid_q;
  assign slot_tlb_ok      = slot_tlb_ok_q;
  assign slot_replayed    = slot_replayed_q;
  assign slot_addr        = slot_addr_q;
  assign slot_id          = slot_id_q;
  assign slot_st_vcolor   = slot_st_vcolor_q;
  assign slot_data        = slot_data_q;
  assign slot_strb        = slot_strb_q;
  assign icache_req_s2    = icache_req_r_q;
  assign s2f_valid        = s2f_valid_q;
  assign s2f_id           = s2f_id_q;
  assign s2f_dirty        = s2f_dirty_q;
  assign s2f_pf           = s2f_pf_q;
  assign s2f_vcolor       = s2f_vcolor_q;
  assign slot_pf          = slot_pf_q;
  assign slot_pf_llc      = slot_pfllc_q;
  assign slot_perf_replay = slot_prep_q;
  assign slot_pc          = slot_pc_q;
  assign slot_va          = slot_va_q;
  assign s2f_line         = s2f_line_q;
  assign s2f_data         = s2f_data_q;
  assign probe_p2         = probe_p2_q;
  assign probe_syn        = probe_syn_q;

  // ------------------------------------------------------------------ request selection per port
  logic [NSLOT-1:0] use_pend, use_new, req_v;
  logic [NLD-1:0]   pf_sel, perf_rep_d, req_tlb_ok;
  logic [PA_BITS-1:0] req_addr [NSLOT];
  logic [31:0]      req_id   [NSLOT];
  logic [1:0]            req_st_vcolor [NST];
  logic [LINE_BITS-1:0]  req_data [NST];
  logic [LINE_BYTES-1:0] req_strb [NST];

  always_comb begin
    for (int i = 0; i < NSLOT; i++) begin
      if (i < NLD) begin
        // Cancelled speculative VIPT loads (!slot_tlb_ok_q) never enter the hidden retry latch
        retry_issue[i] = slot_valid_q[i] && slot_tlb_ok_q[i] && slot_replayed_q[i] &&
                         !slot_id_q[i][31] && !rty_valid_q[i];
      end else begin
        retry_issue[i] = slot_valid_q[i] && slot_replayed_q[i] && !slot_id_q[i][31] && !rty_valid_q[i];
      end
    end
  end

  for (genvar i = 0; i < NSLOT; i++) begin : g_sel
    logic real_v;
    logic [PA_BITS-1:0] real_addr;
    logic [31:0] real_id;
    if (i < NLD) begin : g_ld
      assign real_v    = ld_req_valid[i];
      assign real_addr = ld_req_addr[i];
      assign real_id   = ld_req_id[i];
    end else begin : g_st
      assign real_v    = st_req_valid[i-NLD];
      assign real_addr = st_req_addr[i-NLD];
      assign real_id   = st_req_id[i-NLD];
    end
    assign use_pend[i] = !real_v && !blocked[i] && rty_valid_q[i];
    assign use_new[i]  = !real_v && !blocked[i] && !use_pend[i] && retry_issue[i];
    assign req_v[i]    = real_v || use_pend[i] || use_new[i];
    assign req_addr[i] = real_v ? real_addr : (use_pend[i] ? rty_addr_q[i] : slot_addr_q[i]);
    assign req_id[i]   = real_v ? real_id   : (use_pend[i] ? rty_id_q[i]   : slot_id_q[i]);
  end
  logic [31:0] req_pc [NLD];
  logic [38:0] req_va [NLD];
  for (genvar i = 0; i < NLD; i++) begin : g_ldp
    assign req_pc[i]     = ld_req_valid[i] ? ld_req_pc[i]     : (use_pend[i] ? rty_pc_q[i] : slot_pc_q[i]);
    assign req_va[i]     = ld_req_valid[i] ? ld_req_va[i]     : (use_pend[i] ? rty_va_q[i] : slot_va_q[i]);
    assign req_tlb_ok[i] = ld_req_valid[i] ? ld_req_tlb_ok[i] : 1'b1;
  end
  for (genvar i = 0; i < NST; i++) begin : g_stp
    assign req_st_vcolor[i] = st_req_valid[i] ? st_req_vcolor[i]
                                              : (use_pend[NLD+i] ? rty_st_vcolor_q[i] : slot_st_vcolor_q[i]);
    assign req_data[i]      = st_req_valid[i] ? st_req_data[i]
                                              : (use_pend[NLD+i] ? rty_data_q[i] : slot_data_q[i]);
    assign req_strb[i]      = st_req_valid[i] ? st_req_strb[i]
                                              : (use_pend[NLD+i] ? rty_strb_q[i] : slot_strb_q[i]);
  end

  // ------------------------------------------------------------------ fill & synonym-evict snapshot control (pure FF!)
  logic syn_evict_hold, syn_evict_launch, syn_blocks_banks;
  logic fill_hold, fill_occupies_bank, fill_snap;
  assign syn_evict_hold       = (probe_syn_q.state == SYN_EVICT_S2);
  assign syn_evict_launch     = (probe_syn_q.state == SYN_EVICT_S1) && !s2f_valid_q;
  assign syn_blocks_banks     = syn_evict_launch || syn_evict_hold;
  assign syn_blocks_banks_o   = syn_blocks_banks;
  assign same_fill            = s2f_valid_q && fr_valid && (s2f_line_q == fr_line) && (s2f_vcolor_q == fr_vcolor);
  assign fill_hold            = same_fill && !s2_fill_valid;
  assign fill_occupies_bank   = syn_blocks_banks || fr_valid || s2f_valid_q;
  assign fill_snap            = !syn_blocks_banks && fr_valid && !same_fill && !s2_fill_valid;
  assign fill_occupies_bank_o = fill_occupies_bank;

  // ------------------------------------------------------------------ word-bank grant (VA[5:3] for loads, 8 banks)
  // Order: fill/syn (all 8 banks) > SWB preempt > P3 probe > load retries > loads.
  // DC_ST_NOBANK=1: stores only read their dedicated Tag SRAM and enqueue into SWB (never read 1RW Data SRAM),
  // so stores do NOT arbitrate 8 word banks and do NOT set s1_rd_bank_busy / pf_bank_busy.
  // Factor mutually-exclusive priority flags (is_p3_probe / retry_first / is_new_ld) ahead of req_bank comparison.
  logic [NSLOT-1:0]    grant;
  logic [NLD-1:0]      retry_first, is_p3_probe, is_new_ld, req_b0;
  logic [WBANK_W-1:0]         req_bank    [NLD];
  logic [WBANK_W-1:0]         ff_bank     [NLD];
  logic [NLD-1:0][WBANKS-1:0] req_bank_oh;
  for (genvar i = 0; i < NLD; i++) begin : g_bank
    assign is_p3_probe[i] = (icache_req == 3'(i)) && ld_req_valid[i];
    assign retry_first[i] = use_pend[i] || use_new[i];
    assign is_new_ld[i]   = ld_req_valid[i] && (icache_req != 3'(i));
    assign ff_bank[i]     = use_pend[i] ? rty_va_q[i][SB_OFF +: WBANK_W]
                                        : slot_va_q[i][SB_OFF +: WBANK_W];
    assign req_bank[i]    = ld_req_valid[i] ? ld_req_va[i][SB_OFF +: WBANK_W] : ff_bank[i];
    assign req_bank_oh[i] = ld_req_valid[i] ? (WBANKS'(1) << ld_req_va[i][SB_OFF +: WBANK_W])
                          : retry_first[i]  ? (WBANKS'(1) << ff_bank[i])
                                            : '0;
    assign req_b0[i]      = req_bank_oh[i][0];
  end
  for (genvar i = 0; i < NLD; i++) begin : g_grant_ld
    logic no_earlier_same_bank;
    always_comb begin
      no_earlier_same_bank = 1'b1;
      for (int j = 0; j < NLD; j++) begin
        logic j_beats_i;
        j_beats_i = (is_p3_probe[j] && (!is_p3_probe[i] || (j < i))) ||
                    (retry_first[j] && !is_p3_probe[i] && (!retry_first[i] || (j < i))) ||
                    (is_new_ld[j]   && is_new_ld[i] && (j < i));
        if (j != i && req_v[j] && (req_bank[j] == req_bank[i]) && j_beats_i)
          no_earlier_same_bank = 1'b0;
      end
      grant[i] = req_v[i] && !fill_occupies_bank &&
                 !swb_preempt_mask[req_bank[i]] && no_earlier_same_bank;
    end
  end
  for (genvar i = 0; i < NST; i++) begin : g_grant_st
    assign grant[NLD+i] = req_v[NLD+i] && !fill_occupies_bank && !st_swb_full;
  end

  // ------------------------------------------------------------------ prefetch tag probe (lowest priority, bank 0)
  // Exact identity: if !fill_occupies_bank && !swb_preempt_mask[0], then some granted load uses bank 0
  // iff some requesting load targets bank 0 (eliminates grant[]/priority from pf_bank_busy & pf_sel).
  logic              pf_bank_busy, pf_go;
  logic [NLD-1:0]    idle_first;
  always_comb begin
    pf_bank_busy = fill_occupies_bank || swb_preempt_mask[0] || (|req_b0);
    idle_first = '0;
    for (int i = NLD - 1; i >= 0; i--) if (!req_v[i]) begin
      idle_first = '0;
      idle_first[i] = 1'b1;
    end
    pf_go  = pf_head_valid && (|idle_first) && !pf_bank_busy;
    pf_sel = pf_go ? idle_first : '0;
  end
  assign pf_taken = pf_go;

  // Exact strict-total-order identity: if !fill_occupies_bank && !swb_preempt_mask[b], some granted load uses bank b
  // iff at least one requesting load targets bank b (completely removes cross-port grant[] arbiter from u_swb!).
  logic [WBANKS-1:0] any_req_bank;
  always_comb begin
    any_req_bank = '0;
    for (int j = 0; j < NLD; j++) any_req_bank = any_req_bank | req_bank_oh[j];
    for (int b = 0; b < WBANKS; b++) begin
      s1_rd_bank_busy[b] = fill_occupies_bank ||
                           (!swb_preempt_mask[b] &&
                            (any_req_bank[b] || ((b == 0) && pf_head_valid && !(&req_v[NLD-1:0]))));
    end
  end
`ifndef SYNTHESIS
  logic [WBANKS-1:0] chk_s1_rd_bank_busy;
  always_comb begin
    for (int b = 0; b < WBANKS; b++) begin
      chk_s1_rd_bank_busy[b] = fill_occupies_bank || (pf_go && (b == 0));
      for (int j = 0; j < NLD; j++) begin
        if (grant[j] && (req_bank[j] == WBANK_W'(b))) chk_s1_rd_bank_busy[b] = 1'b1;
      end
    end
  end
  assert property (@(posedge clk) disable iff (!rst_n) (s1_rd_bank_busy == chk_s1_rd_bank_busy));
`endif
  for (genvar i = 0; i < NLD; i++) begin : g_prep
    assign perf_rep_d[i] = ld_req_valid[i] ? ld_req_replay[i] : 1'b1;
  end

  // ------------------------------------------------------------------ next state: fill snapshot
  logic [NSLOT-1:0] rty_set;
  assign rty_set = retry_issue & ~use_new;

  logic [NST-1:0][LINE_BITS-1:0]  md_line;
  logic [NST-1:0][LINE_BYTES-1:0] ms_line;
  always_comb begin
    for (int p = 0; p < NST; p++) begin
      md_line[p] = mrg_data[p];
      ms_line[p] = mrg_strb[p];
    end
  end

  logic                 s2f_valid_d, s2f_dirty_d, s2f_pf_d;
  logic [1:0]           s2f_vcolor_d;
  logic [MSHR_IDW-1:0]  s2f_id_d;
  logic [LINE_W-1:0]    s2f_line_d;
  logic [LINE_BITS-1:0] s2f_data_d;
  always_comb begin
    if (fill_hold) begin
      s2f_valid_d  = 1'b1;
      s2f_id_d     = s2f_id_q;
      s2f_line_d   = s2f_line_q;
      s2f_vcolor_d = s2f_vcolor_q;
      s2f_dirty_d  = s2f_dirty_q;
      s2f_pf_d     = s2f_pf_q;
      s2f_data_d   = s2f_data_q;
    end else begin
      s2f_valid_d  = fill_snap;
      s2f_id_d     = fill_snap ? fr_id     : '0;
      s2f_line_d   = fill_snap ? fr_line   : '0;
      s2f_vcolor_d = fill_snap ? fr_vcolor : 2'd0;
      s2f_dirty_d  = fill_snap && fr_dirty;
      s2f_pf_d     = fill_snap && fr_pf;
      s2f_data_d   = fill_snap ? fr_data   : '0;
    end
    if (s2f_valid_d) begin
      s2f_data_d = line_merge_n(s2f_data_d, mrg_en, md_line, ms_line);
      if (|mrg_en) s2f_dirty_d = 1'b1;
    end
  end
`ifndef SYNTHESIS
  // Store-to-fill merge (mrg_en) must never fire when S1 does not snapshot/hold fill_req (e.g. syn_blocks_banks)
  assert property (@(posedge clk) disable iff (!rst_n) (|mrg_en) |-> s2f_valid_d);
`endif

  // Synchronous SRAM read launch (VIPT: VA[13:6] for loads, {vcolor, PA[11:6]} for stores/fill)
  assign s1_rd_en      = (req_v & grant) | {{NST{1'b0}}, pf_sel};
  assign s1_ld_data_re = req_v[NLD-1:0] & grant[NLD-1:0];
  assign s1_fs_en      = syn_blocks_banks || s2f_valid_d;
  assign s1_fs_set     = syn_blocks_banks ? probe_syn_q.syn_set : {s2f_vcolor_d, s2f_line_d[PAGE_SET_W-1:0]};
  for (genvar i = 0; i < NLD; i++) begin : g_s1_wbank
    assign s1_rd_wbank[i] = req_va[i][SB_OFF +: WBANK_W];
  end
  wire [SET_W-1:0] pf_head_set = {pf_head_vcolor, pf_head_line[PAGE_SET_W-1:0]};
  for (genvar i = 0; i < NSLOT; i++) begin : g_s1_rset
    if (i < NLD) begin : g_ld_rset
      // When !req_v[i] (!ld_req_valid[i] && !retry_first[i]), s1_rd_set[i] is only sampled when pf_sel[i]==1,
      // so pre-selecting non_real_set (independent of ld_req_valid[i]) leaves a single 2:1 mux on ld_req_valid[i].
      wire [SET_W-1:0] non_real_set = (!blocked[i] && (rty_valid_q[i] || retry_issue[i]))
                                      ? (rty_valid_q[i] ? rty_va_q[i][OFF_W +: SET_W]
                                                        : slot_va_q[i][OFF_W +: SET_W])
                                      : pf_head_set;
      assign s1_rd_set[i] = ld_req_valid[i] ? ld_req_va[i][OFF_W +: SET_W] : non_real_set;
`ifndef SYNTHESIS
      assert property (@(posedge clk) disable iff (!rst_n)
        s1_rd_en[i] |-> (s1_rd_set[i] == (pf_sel[i] ? pf_head_set : req_va[i][OFF_W +: SET_W])));
`endif
    end else begin : g_st_rset
      assign s1_rd_set[i] = {req_st_vcolor[i-NLD], req_addr[i][OFF_W +: PAGE_SET_W]};
    end
  end

  // ------------------------------------------------------------------ 3-Stage Probe Engine (P0 & P1) + SYN FSM
  // P0 & P1 read strictly pure registered FFs (zero S2 Tag SRAM feedback into S1 SRAM / bank arb!).
  wire [MSHR_N-1:0] p0_need_mask = mshr_probe_need_mask & ~probe_inflight_q;
  logic [MSHR_N-1:0] p0_pick_oh;
  logic              p0_pick_any;
  logic [MSHR_IDW-1:0] p0_pick_id;
  ttg_first_set #(.N(MSHR_N)) u_p0_pick (.req(p0_need_mask), .onehot(p0_pick_oh), .any(p0_pick_any));
  ttg_onehot_to_idx #(.N(MSHR_N), .IDXW(MSHR_IDW)) u_p0_id (.onehot(p0_pick_oh), .idx(p0_pick_id));

  wire [SET_W-1:0] s2f_set_q = {s2f_vcolor_q, s2f_line_q[PAGE_SET_W-1:0]};

  probe_p0_t        probe_p0_d;
  probe_p2_t        probe_p2_d;
  syn_evict_t       probe_syn_d;
  logic [MSHR_N-1:0] probe_inflight_d;

  always_comb begin
    logic [MSHR_N-1:0] next_inflight;
    logic              p0_free_for_new, p0_canceled;
    logic [PROBE_PORTS-1:0] port_free;
    logic [3:0]        new_tried, p0_tried;
    logic [1:0]        launched;
    logic              done_launch;
    logic [LINE_W-1:0] npa;
    logic [1:0]        nvc;
    logic [1:0]        probe_c;
    logic [SET_W-1:0]  p0_cset;

    next_inflight   = probe_inflight_q & ~p2_clear_inflight;
    probe_p0_d      = probe_p0_q;
    probe_p2_d      = '0;
    probe_syn_d     = probe_syn_q;
    probe_rd_en     = '0;
    probe_c         = 2'd0;
    p0_cset         = '0;
    for (int p = 0; p < PROBE_PORTS; p++) probe_rd_set[p] = '0;

    // 1. Update Synonym Evict FSM next state (SYN_EVICT_S1 -> S2; IDLE/S2 takes syn_after_s2)
    if (probe_syn_q.state == SYN_EVICT_S1) begin
      if (!mshr_valid_mask[probe_syn_q.mshr_id]) begin
        probe_syn_d = '0;
        next_inflight[probe_syn_q.mshr_id] = 1'b0;
      end else if (syn_evict_launch) begin
        probe_syn_d.state = SYN_EVICT_S2;
      end
    end else begin
      probe_syn_d = syn_after_s2;
    end

    // 2. Stage P1: Launch burst Tag SRAM reads from pure FF probe_p0_q -> probe_p2_d
    p0_free_for_new = !probe_p0_q.valid;
    p0_canceled     = !mshr_probe_need_mask[probe_p0_q.mshr_id] ||
                      ((probe_syn_q.state != SYN_IDLE) && (probe_syn_q.mshr_id == probe_p0_q.mshr_id));
    // Under probe_syn_q.state == SYN_IDLE && !s2f_valid_q (the only branch reading port_free),
    // syn_blocks_banks == 0, same_fill == 0, and s2_fill_valid == 0, so s1_fs_en === fr_valid.
    port_free[0] = !fr_valid;
    for (int p = 1; p < PROBE_PORTS; p++) port_free[p] = !s1_rd_en[NLD + p - 1];
    new_tried       = probe_p0_q.tried_mask;
    launched        = 2'd0;
    done_launch     = 1'b0;

    if (probe_p0_q.valid) begin
      if (p0_canceled) begin
        probe_p0_d = '0;
        if (!((probe_syn_q.state != SYN_IDLE) && (probe_syn_q.mshr_id == probe_p0_q.mshr_id))) begin
          next_inflight[probe_p0_q.mshr_id] = 1'b0;
        end
        p0_free_for_new = 1'b1;
      end else if (probe_syn_q.state == SYN_IDLE) begin
        if (probe_p0_q.skip_sram || (probe_p0_q.tried_mask == 4'hF)) begin
          probe_p2_d = '{valid: 1'b1, is_final: 1'b1, skip_sram: 1'b1,
                         mshr_id: probe_p0_q.mshr_id, pa_line: probe_p0_q.pa_line};
          probe_p0_d      = '0;
          p0_free_for_new = 1'b1;
        end else if (!s2f_valid_q) begin
          for (int k = 1; k <= 3; k++) begin
            probe_c = probe_p0_q.target_vcolor + 2'(k);
            if (!new_tried[probe_c]) begin
              for (int p = 0; p < PROBE_PORTS; p++) begin
                if (!new_tried[probe_c] && port_free[p]) begin
                  port_free[p]       = 1'b0;
                  probe_rd_en[p]     = 1'b1;
                  probe_rd_set[p]    = {probe_c, probe_p0_q.pa_line[PAGE_SET_W-1:0]};
                  new_tried[probe_c] = 1'b1;
                  launched           = launched + 2'd1;
                end
              end
            end
          end
          if (launched != 2'd0) begin
            done_launch = (new_tried == 4'hF);
            probe_p2_d  = '{valid: 1'b1, is_final: done_launch, skip_sram: 1'b0,
                            mshr_id: probe_p0_q.mshr_id, pa_line: probe_p0_q.pa_line};
            if (done_launch) begin
              probe_p0_d      = '0;
              p0_free_for_new = 1'b1;
            end else begin
              probe_p0_d.tried_mask = new_tried;
            end
          end
        end
      end
    end

    // 3. Stage P0: Pre-arbitrate next unprobed MSHR + pre-skip empty sets via valid_q FFs (+ same-cycle fw_en fwd)
    nvc      = mshr_vcolor[p0_pick_id];
    npa      = mshr_line_addr[p0_pick_id];
    p0_tried = 4'(1) << nvc;
    if (p0_free_for_new && (probe_syn_q.state == SYN_IDLE) && p0_pick_any) begin
      for (int c = 0; c < 4; c++) begin
        if (!p0_tried[c]) begin
          p0_cset = {2'(c), npa[PAGE_SET_W-1:0]};
          if (!(set_any_valid[p0_cset] || (s2_fill_valid && (s2f_set_q == p0_cset)))) begin
            p0_tried[c] = 1'b1;
          end
        end
      end
      probe_p0_d = '{valid: 1'b1, mshr_id: p0_pick_id, pa_line: npa,
                     target_vcolor: nvc, tried_mask: p0_tried, skip_sram: (p0_tried == 4'hF)};
      next_inflight[p0_pick_id] = 1'b1;
    end

    // Partial-burst synonym collision safety rule (FF D-pin only; zero path into S1 SRAM or bank arb!)
    if (probe_p0_d.valid) begin
      if (p2_clear_inflight[probe_p0_d.mshr_id] ||
          ((syn_after_s2.state != SYN_IDLE) && (syn_after_s2.mshr_id == probe_p0_d.mshr_id))) begin
        probe_p0_d = '0;
      end
    end

    probe_inflight_d = next_inflight & mshr_valid_mask;
    if (probe_p0_d.valid) probe_inflight_d[probe_p0_d.mshr_id] = 1'b1;
  end

`ifndef SYNTHESIS
  assert property (@(posedge clk) disable iff (!rst_n)
    (!s2f_valid_q && (probe_syn_q.state == SYN_IDLE)) |-> (s1_fs_en == fr_valid));
`endif

  // ------------------------------------------------------------------ registers
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      slot_valid_q     <= '0;
      slot_tlb_ok_q    <= '1;
      slot_replayed_q  <= '0;
      rty_valid_q      <= '0;
      icache_req_r_q   <= '0;
      s2f_valid_q      <= 1'b0;
      probe_p0_q       <= '0;
      probe_p2_q       <= '0;
      probe_syn_q      <= '0;
      probe_inflight_q <= '0;
    end else begin
      slot_valid_q     <= req_v | {{NST{1'b0}}, pf_sel};
      slot_pf_q        <= pf_sel;
      slot_replayed_q  <= req_v & ~grant;
      for (int i = 0; i < NLD; i++) begin
        slot_tlb_ok_q[i] <= pf_sel[i] ? 1'b1 : (req_v[i] ? req_tlb_ok[i] : 1'b1);
      end
      for (int i = 0; i < NSLOT; i++) begin
        if (use_pend[i]) rty_valid_q[i] <= 1'b0;
        else if (rty_set[i]) rty_valid_q[i] <= 1'b1;
      end
      icache_req_r_q   <= icache_req;
      s2f_valid_q      <= s2f_valid_d;
      probe_p0_q       <= probe_p0_d;
      probe_p2_q       <= probe_p2_d;
      probe_syn_q      <= probe_syn_d;
      probe_inflight_q <= probe_inflight_d;
    end
  end

  // payload registers (only consumed while matching valid bit is set)
  always_ff @(posedge clk) begin
    for (int i = 0; i < NSLOT; i++) begin
      slot_addr_q[i] <= req_addr[i];
      slot_id_q[i]   <= req_id[i];
      if (i < NLD) begin
        if (pf_sel[i < NLD ? i : 0]) begin
          slot_addr_q[i] <= {pf_head_line, {OFF_W{1'b0}}};
          slot_id_q[i]   <= 32'h8000_0000;
        end
        slot_pfllc_q[i < NLD ? i : 0] <= pf_head_llc;
        slot_prep_q[i < NLD ? i : 0]  <= pf_sel[i < NLD ? i : 0] ? 1'b1 : perf_rep_d[i < NLD ? i : 0];
        slot_pc_q[i < NLD ? i : 0]    <= req_pc[i < NLD ? i : 0];
        slot_va_q[i < NLD ? i : 0]    <= pf_sel[i < NLD ? i : 0]
            ? {25'd0, pf_head_vcolor, pf_head_line[PAGE_SET_W-1:0], 6'd0}
            : req_va[i < NLD ? i : 0];
      end
      if (rty_set[i]) begin
        rty_addr_q[i] <= slot_addr_q[i];
        rty_id_q[i]   <= slot_id_q[i];
      end
    end
    for (int i = 0; i < NLD; i++) begin
      if (rty_set[i]) begin
        rty_pc_q[i] <= slot_pc_q[i];
        rty_va_q[i] <= slot_va_q[i];
      end
    end
    for (int p = 0; p < NST; p++) begin
      slot_st_vcolor_q[p] <= req_st_vcolor[p];
      slot_data_q[p]      <= req_data[p];
      slot_strb_q[p]      <= req_strb[p];
      if (rty_set[NLD+p]) begin
        rty_st_vcolor_q[p] <= slot_st_vcolor_q[p];
        rty_data_q[p]      <= slot_data_q[p];
        rty_strb_q[p]      <= slot_strb_q[p];
      end
    end
    s2f_id_q     <= s2f_id_d;
    s2f_dirty_q  <= s2f_dirty_d;
    s2f_pf_q     <= s2f_pf_d;
    s2f_vcolor_q <= s2f_vcolor_d;
    s2f_line_q   <= s2f_line_d;
    s2f_data_q   <= s2f_data_d;
  end

endmodule
`default_nettype wire
