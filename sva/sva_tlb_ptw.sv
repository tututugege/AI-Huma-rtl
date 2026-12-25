// SVA checkers for ITLB/DTLB (sva_tlb_core) and PTW + L2TLB + Sv39 PTE (sva_ptw).
// Strictly guarded by `ifndef SYNTHESIS for zero synthesis impact.
`default_nettype none
`ifndef SYNTHESIS
/* verilator lint_off DECLFILENAME */ // multi-checker SVA file: sva_tlb_core + sva_ptw

// =========================================================================
// 1. ITLB & DTLB Core Checker (bound to tlb_mmu_core -> covers ITLB + DTLB!)
// =========================================================================
module sva_tlb_core
  import ttg_cfg_pkg::*;
  import tlb_mmu_pkg::*;
#(
  parameter int LANES   = 5,
  parameter bit FETCH   = 1'b0,
  parameter int ENTRIES = 64
) (
  input logic                  clk,
  input logic                  rst_n,
  input logic                  fence,
  input logic                  cancel,
  input logic                  ptw_flush,
  input logic [ENTRIES-1:0]    entry_valid,
  input logic [ENTRIES-1:0]    entry_asid_ok,
  input logic [LVL_W-1:0]      entry_level [ENTRIES],
  input logic [VPN_W-1:0]      entry_vpn   [ENTRIES],
  /* verilator lint_off UNUSEDSIGNAL */ // xlat payload unused in tag overlap SVA
  input tlb_mmu_entry_t        entry       [ENTRIES],
  /* verilator lint_on UNUSEDSIGNAL */
  input logic                  req_valid   [LANES],
  input logic [XLEN_BITS-1:0]  req_vaddr   [LANES],
  input logic                  resp_valid  [LANES],
  input logic                  refill_valid_end,
  /* verilator lint_off UNUSEDSIGNAL */ // xlat payload unused in tag overlap SVA
  input tlb_mmu_entry_t        refill_end
  /* verilator lint_on UNUSEDSIGNAL */
);

  // ---- 1. sfence.vma cleanly invalidates all TLB entries on next cycle ----
  a_tlb_sfence_clears_all: assert property (@(posedge clk) disable iff (!rst_n)
    fence |=> (entry_valid == '0))
    else $error("[SVA_TLB] (FETCH=%0b) stale TLB entry survived sfence.vma: entry_valid=%b", FETCH, entry_valid);

  a_tlb_sfence_flushes_ptw: assert property (@(posedge clk) disable iff (!rst_n)
    fence |-> ptw_flush)
    else $error("[SVA_TLB] (FETCH=%0b) fence did not assert ptw_flush", FETCH);

  // No translation response may fire during fence or cancel
  logic any_resp_v;
  always_comb begin
    any_resp_v = 1'b0;
    for (int l = 0; l < LANES; l++) any_resp_v |= resp_valid[l];
  end

  a_tlb_quiesce_on_fence_cancel: assert property (@(posedge clk) disable iff (!rst_n)
    (fence || cancel) |-> !any_resp_v)
    else $error("[SVA_TLB] (FETCH=%0b) resp_valid asserted during fence=%0b cancel=%0b", FETCH, fence, cancel);

  // ---- 2. ITLB / DTLB lookup hit way $onehot0 on every active lookup lane ----
  for (genvar l = 0; l < LANES; l++) begin : g_lane_oh
    logic [ENTRIES-1:0] match_l;
    always_comb begin
      for (int i = 0; i < ENTRIES; i++) begin
        match_l[i] = entry_asid_ok[i] && vpn_match(entry_level[i], entry_vpn[i], req_vaddr[l][12 +: VPN_W]);
      end
    end

    a_tlb_hit_way_oh0: assert property (@(posedge clk) disable iff (!rst_n)
      (req_valid[l] && !fence && !cancel) |-> $onehot0(match_l))
      else $error("[SVA_TLB] (FETCH=%0b) lane %0d multi-way TLB hit: %b (va=%0h)",
                  FETCH, l, match_l, req_vaddr[l]);
  end

  // ---- 3. Post-refill deduplication (no two valid entries overlap after refill) ----
  logic post_refill_chk_q;
  tlb_mmu_tag_t last_refill_tag_q;
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      post_refill_chk_q <= 1'b0;
      last_refill_tag_q <= '0;
    end else begin
      post_refill_chk_q <= refill_valid_end && !fence;
      if (refill_valid_end && !fence) last_refill_tag_q <= refill_end.tag;
    end
  end

  int overlap_cnt;
  always_comb begin
    overlap_cnt = 0;
    if (post_refill_chk_q) begin
      for (int i = 0; i < ENTRIES; i++) begin
        if (entry_valid[i] && tags_overlap(entry[i].tag, last_refill_tag_q)) overlap_cnt++;
      end
    end
  end

  a_tlb_no_overlap_after_refill: assert property (@(posedge clk) disable iff (!rst_n)
    post_refill_chk_q |-> (overlap_cnt <= 1))
    else $error("[SVA_TLB] (FETCH=%0b) %0d overlapping valid TLB entries after refill (vpn=%0h)",
                FETCH, overlap_cnt, last_refill_tag_q.vpn);

  c_tlb_sfence: cover property (@(posedge clk) disable iff (!rst_n) fence);
  c_tlb_refill: cover property (@(posedge clk) disable iff (!rst_n) refill_valid_end && !fence);

endmodule

// =========================================================================
// 2. PTW 4-Slot Queue, L2TLB SFENCE, Watchdog, & Sv39 PTE Checker (bound to ptw_walk_engine)
// =========================================================================
module sva_ptw
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
#(
  parameter int WATCHDOG_CYC = 16384
) (
  input logic                       clk,
  input logic                       rst_n,
  // Walker FSM
  input ptw_state_e                 state_q,
  input logic                       owner_q,
  // DTLB 4-slot queue state
  input logic [DTLB_WALK_SLOTS-1:0] dtlb_valid_v,
  input logic [DTLB_WALK_SLOTS-1:0] dtlb_stlb_rd_v,
  input logic [DTLB_WALK_SLOTS-1:0] dtlb_stlb_chk_v,
  input logic [DTLB_WALK_SLOTS-1:0] dtlb_in_ptw_v,
  input logic [DTLB_WALK_SLOTS-1:0] dtlb_resp_rdy_v,
  input logic                       dtlb_resp_v_q,
  input logic                       dtlb_flush,
  input logic                       dtlb_req_valid,
  input logic                       dtlb_req_ready,
  input logic                       dtlb_resp_consumed,
  // SFENCE & L2TLB/STLB/SP/PWC
  input logic                       sfence_flush,
  input logic                       stlb_any_valid,
  input logic [PT_SP_N-1:0]         sp_valid_q,
  input logic [PT_PWC_N-1:0]        pwc_valid_q,
  input logic                       stlb_wr_pend_v,
  input logic                       lk_rd_en,
  input logic                       wr_stlb,
  input logic                       in_itlb_stlb_lk,
  input logic                       dtlb_chk_en,
  // PTE classifier (Sv39 PA >= 2^PA_BITS check)
  input logic                       event_hit,
  input logic [XLEN_BITS-1:0]       event_data,
  input logic [PT_LVL_W-1:0]        pte_level,
  input logic                       pte_fault,
  input logic                       pte_pointer,
  input logic                       pte_leaf,
  input logic [PT_PPN_W-1:0]        pte_ppn
);

  // ---- 1. sfence.vma & dtlb_flush clean invalidation ----
  a_ptw_sfence_clears_l2tlb: assert property (@(posedge clk) disable iff (!rst_n)
    sfence_flush |=> (!stlb_any_valid && (sp_valid_q == '0) && (pwc_valid_q == '0) && !stlb_wr_pend_v))
    else $error("[SVA_PTW] stale L2TLB/SP/PWC entry survived sfence_flush (stlb=%0b sp=%b pwc=%b pend=%0b)",
                stlb_any_valid, sp_valid_q, pwc_valid_q, stlb_wr_pend_v);

  a_ptw_dtlb_flush_clears_q: assert property (@(posedge clk) disable iff (!rst_n)
    dtlb_flush |=> ((dtlb_valid_v == '0) && !dtlb_resp_v_q))
    else $error("[SVA_PTW] DTLB 4-slot walk queue not cleared after dtlb_flush (v=%b resp=%0b)",
                dtlb_valid_v, dtlb_resp_v_q);

  // ---- 2. PTW 4-slot walk queue state & handshake invariants ----
  a_ptw_state_legal: assert property (@(posedge clk) disable iff (!rst_n)
    state_q inside {PW_IDLE, PW_STLB_LK, PW_FIRST_REQ, PW_FIRST_WAIT, PW_NEXT_REQ, PW_NEXT_WAIT})
    else $error("[SVA_PTW] illegal walker state_q=%0d", state_q);

  a_ptw_dtlb_req_hs: assert property (@(posedge clk) disable iff (!rst_n)
    dtlb_req_valid |-> dtlb_req_ready)
    else $error("[SVA_PTW] dtlb_req_valid asserted while dtlb_req_ready=0");

  a_ptw_single_in_ptw: assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(dtlb_in_ptw_v) &&
    ((dtlb_in_ptw_v == '0) || ((state_q != PW_IDLE) && (owner_q == 1'b0))))
    else $error("[SVA_PTW] in_ptw inconsistency: in_ptw=%b state=%0d owner=%0b",
                dtlb_in_ptw_v, state_q, owner_q);

  wire [DTLB_WALK_SLOTS-1:0] stlb_pend_v = dtlb_valid_v & dtlb_stlb_rd_v & ~dtlb_stlb_chk_v;

  a_ptw_single_stlb_pend: assert property (@(posedge clk) disable iff (!rst_n)
    $onehot0(stlb_pend_v))
    else $error("[SVA_PTW] multiple simultaneous pending STLB reads: %b", stlb_pend_v);

  a_ptw_slot_flags_consistent: assert property (@(posedge clk) disable iff (!rst_n)
    ((dtlb_in_ptw_v & ~dtlb_valid_v) == '0) &&
    ((dtlb_resp_rdy_v & ~dtlb_valid_v) == '0) &&
    ((dtlb_in_ptw_v & dtlb_resp_rdy_v) == '0))
    else $error("[SVA_PTW] DTLB slot flag conflict: valid=%b in_ptw=%b resp_rdy=%b",
                dtlb_valid_v, dtlb_in_ptw_v, dtlb_resp_rdy_v);

  a_ptw_stlb_1rw_mutex: assert property (@(posedge clk) disable iff (!rst_n)
    !(lk_rd_en && wr_stlb) && !(in_itlb_stlb_lk && dtlb_chk_en))
    else $error("[SVA_PTW] 1RW STLB conflict: lk_rd=%0b wr=%0b itlb_lk=%0b dtlb_chk=%0b",
                lk_rd_en, wr_stlb, in_itlb_stlb_lk, dtlb_chk_en);

  // ---- 3. Zero livelock watchdog (walker & all 4 DTLB walk slots) ----
  ptw_state_e  state_prev_q;
  int unsigned walk_age_q;
  logic [DTLB_WALK_SLOTS-1:0] slot_sig_prev_q [3];
  int unsigned slot_age_q [DTLB_WALK_SLOTS];

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      state_prev_q <= PW_IDLE;
      walk_age_q   <= 0;
      for (int k = 0; k < 3; k++) slot_sig_prev_q[k] <= '0;
      for (int s = 0; s < DTLB_WALK_SLOTS; s++) slot_age_q[s] <= 0;
    end else begin
      state_prev_q <= state_q;
      if ((state_q == PW_IDLE) || (state_q != state_prev_q) || event_hit) begin
        walk_age_q <= 0;
      end else if (walk_age_q <= WATCHDOG_CYC) begin
        walk_age_q <= walk_age_q + 1;
      end

      slot_sig_prev_q[0] <= dtlb_stlb_chk_v;
      slot_sig_prev_q[1] <= dtlb_in_ptw_v;
      slot_sig_prev_q[2] <= dtlb_resp_rdy_v;
      for (int s = 0; s < DTLB_WALK_SLOTS; s++) begin
        if (!dtlb_valid_v[s] || dtlb_resp_consumed ||
            (dtlb_stlb_chk_v[s] != slot_sig_prev_q[0][s]) ||
            (dtlb_in_ptw_v[s]   != slot_sig_prev_q[1][s]) ||
            (dtlb_resp_rdy_v[s] != slot_sig_prev_q[2][s])) begin
          slot_age_q[s] <= 0;
        end else if (slot_age_q[s] <= WATCHDOG_CYC) begin
          slot_age_q[s] <= slot_age_q[s] + 1;
        end
      end
    end
  end

  a_ptw_walker_liveness: assert property (@(posedge clk) disable iff (!rst_n)
    walk_age_q < WATCHDOG_CYC)
    else $error("[SVA_PTW] walker livelock: stuck in state=%0d owner=%0b for >=%0d cycles",
                state_q, owner_q, WATCHDOG_CYC);

  for (genvar s = 0; s < DTLB_WALK_SLOTS; s++) begin : g_slot_wd
    a_ptw_slot_liveness: assert property (@(posedge clk) disable iff (!rst_n)
      slot_age_q[s] < WATCHDOG_CYC)
      else $error("[SVA_PTW] DTLB walk slot %0d livelock (>=%0d cycles)", s, WATCHDOG_CYC);
  end

  // ---- 4. Sv39 PTE invariant: valid leaf PTE never produces PA >= 2^PA_BITS without fault ----
  wire [63:0] pte64 = 64'(event_data);

  a_ptw_pte_class_oh: assert property (@(posedge clk) disable iff (!rst_n)
    event_hit |-> $onehot({pte_fault, pte_pointer, pte_leaf}))
    else $error("[SVA_PTW] PTE classification not one-hot: f=%0b p=%0b l=%0b pte=%0h",
                pte_fault, pte_pointer, pte_leaf, pte64);

  a_ptw_sv39_pa_oob_fault: assert property (@(posedge clk) disable iff (!rst_n)
    (event_hit && (pte64[63:10+PPN_BITS] != '0)) |-> (pte_fault && !pte_leaf && !pte_pointer))
    else $error("[SVA_PTW] Sv39 PTE with PA>=2^PA_BITS or reserved hi bits [63:%0d]=%0h did not fault!",
                10 + PPN_BITS, pte64[63:10+PPN_BITS]);

  a_ptw_sv39_invalid_enc_fault: assert property (@(posedge clk) disable iff (!rst_n)
    (event_hit && (!pte64[0] || (!pte64[1] && pte64[2]))) |-> pte_fault)
    else $error("[SVA_PTW] Sv39 invalid PTE (V=%0b R=%0b W=%0b) did not fault!",
                pte64[0], pte64[1], pte64[2]);

  a_ptw_sv39_superpage_align: assert property (@(posedge clk) disable iff (!rst_n)
    (event_hit && pte_leaf) |->
      (((pte_level != PT_LVL_W'(1)) || (pte_ppn[8:0]  == 9'd0)) &&
       ((pte_level != PT_LVL_W'(2)) || (pte_ppn[17:0] == 18'd0))))
    else $error("[SVA_PTW] misaligned Sv39 superpage leaf level=%0d ppn=%0h accepted without fault!",
                pte_level, pte_ppn);

  a_ptw_sv39_nonleaf_rsvd: assert property (@(posedge clk) disable iff (!rst_n)
    (event_hit && pte_pointer) |-> ((pte_level != '0) && !pte64[7] && !pte64[6] && !pte64[4]))
    else $error("[SVA_PTW] illegal Sv39 non-leaf pointer level=%0d pte[7:0]=%0h accepted!",
                pte_level, pte64[7:0]);

  c_ptw_sfence:    cover property (@(posedge clk) disable iff (!rst_n) sfence_flush);
  c_ptw_pte_leaf:  cover property (@(posedge clk) disable iff (!rst_n) event_hit && pte_leaf);
  c_ptw_pte_fault: cover property (@(posedge clk) disable iff (!rst_n) event_hit && pte_fault);
  c_ptw_4slots:    cover property (@(posedge clk) disable iff (!rst_n) &dtlb_valid_v);

endmodule

/* verilator lint_on DECLFILENAME */
`endif
`default_nettype wire
