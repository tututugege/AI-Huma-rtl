`default_nettype none
// Ref: MemSubSystem/RealDcache.cpp  RealDcache::stage2 + seq (A1-v2 Cycle-3 Track 2 Pure-FF PA Verify)
// Cycle 3, load Track 2 (100% pure-FF inputs — ZERO C2 tlb_mmu -> dcache combinational path!):
//   - Registers dtlb2dc_ok/pa (ONLY at FF D-pin!) alongside u_tag_sram rd_tag/rd_valid/rd_pf and fast_hit/utag_hit_oh.
//   - Drives pure-FF load lookup ports of dcache_wb and dcache_mshr (slots 0..NLD-1).
//   - Verifies 24-bit PA tag hit BEFORE WB bypass (guards C2->C3 eviction-to-WB race), handles prev_fill_same
//     (C2->C3 fill-vs-S3 MSHR race), restores fr_word fill-forward via 1-cycle wb_fwd_q sideband (0 ps on Track 1!),
//     allocates MSHRs after store priority 0, updates PLRU/pf_q/dcache_pf, requests 1RW utag repair, and emits
//     Cycle-3 s3_resp_* to mem_route -> LSU lp_l3.
module dcache_s3_ld
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;
(
  input  logic                      clk,
  input  logic                      rst_n,
  // ---- Cycle 2 -> Cycle 3 capture inputs (dtlb2dc_ok/pa ONLY touch FF D-pins!) ----
  input  logic [NLD-1:0]            c2_slot_valid,
  input  logic [NLD-1:0]            c2_slot_replayed,
  input  logic [NLD-1:0]            c2_retry_issue,
  input  logic [NLD-1:0]            c2_slot_pf,
  input  logic [NLD-1:0]            c2_slot_pf_llc,
  input  logic [NLD-1:0]            c2_slot_perf_replay,
  input  logic [NLD-1:0]            c2_slot_pa_known,
  input  logic [PA_BITS-1:0]        c2_slot_addr_ff [NLD],
  input  logic [31:0]               c2_slot_id      [NLD],
  input  logic [31:0]               c2_slot_pc      [NLD],
  input  logic [38:0]               c2_slot_va      [NLD],
  input  logic [UTAG_W-1:0]         c2_slot_utag    [NLD],
  input  logic [NLD-1:0]            c2_slot_utag_v,
  input  logic [NLD-1:0]            c2_slot_utag_byp,
  input  logic [2:0]                c2_icache_req_s2,
  input  logic [NLD-1:0]            c2_fast_hit,
  input  logic [WAYS-1:0]           c2_utag_hit_oh  [NLD],
  input  logic [WAYS-1:0]           c2_rd_valid     [NLD],
  input  logic [WAYS-1:0]           c2_rd_pf        [NLD],
  input  logic [NLD*WAYS*TAG_W-1:0] c2_rd_tag,
  input  logic [NLD-1:0]            dtlb2dc_ok,
  input  logic [PA_BITS-1:0]        dtlb2dc_pa      [NLD],
  // Cycle-2 fill write -> 1-cycle prev_fill shadow
  input  logic                      c2_fill_valid,
  input  logic [LINE_W-1:0]         c2_fill_line,
  // ---- Cycle-3 lookup responses & MSHR/fill state ----
  input  logic [WAYS-1:0]           s3_live_pf      [NLD],
  input  logic                      s2f_valid,
  input  logic [LINE_W-1:0]         s2f_line,
  input  logic                      fr_valid,
  input  logic [LINE_W-1:0]         fr_line,
  input  logic [NLD-1:0]            byp_valid,
  input  logic [NLD-1:0]            find_hit,
  input  logic [CNT_W-1:0]          free_in,
  input  logic [NST-1:0]            st_cand_in,           // Store MSHR priority 0 candidates
  // ---- Pure-FF Cycle-3 lookup outputs -> dcache_wb, dcache_mshr, dcache_arr, dcache_pf ----
  output logic [NLD-1:0]            s3_lookup_en,
  output logic [NLD-1:0]            s3_pf_o,
  output logic [NLD-1:0]            s3_pf_llc_o,
  output logic [NLD-1:0]            s3_lsu_o,
  output logic [LINE_W-1:0]         s3_line_o       [NLD],
  output logic [SET_W-1:0]          s3_set_o        [NLD],
  output logic [WORD_W-1:0]         s3_word_o       [NLD],
  output logic [1:0]                s3_vcolor_o     [NLD],
  output logic [UTAG_W-1:0]         s3_utag_o       [NLD],
  output logic [NLD-1:0]            s3_utag_v_o,
  output logic [31:0]               s3_id_o         [NLD],
  output logic [31:0]               s3_pc_o         [NLD],
  output logic [38:0]               s3_va_o         [NLD],
  // ---- Cycle-3 responses -> mem_route -> LSU ----
  output logic [NLD-1:0]            s3_resp_valid,
  output logic [31:0]               s3_resp_id      [NLD],
  output logic [1:0]                s3_resp_replay  [NLD],
  output logic [NLD-1:0]            s3_resp_verify_fail,
  output logic [NLD-1:0]            s3_resp_utag_misp,
  output logic [NLD-1:0]            s3_resp_wb_fwd,
  output logic [NLD-1:0]            s3_resp_tlb_cancel,
  // ---- Cycle-3 actions -> wb_fwd_q, u_s1 (utag_rep), u_mshr, u_arr, u_pf ----
  output logic [NLD-1:0]            wb_fwd_en,
  output logic [NLD-1:0]            wb_fwd_from_fr,
  output utag_rep_t                 utag_rep_new,
  output logic [NLD-1:0]            mreq_en,
  output logic [NLD-1:0]            lu_en,
  output logic [1:0]                lu_way          [NLD],
  output logic [WAYS-1:0]           lu_way_oh       [NLD],
  output logic [NLD-1:0]            cand_out,
  output logic [NLD-1:0]            byp_and_hit,
  output logic [NLD-1:0]            pf_cand,
  output logic [NLD-1:0]            acc_valid,
  output logic [LINE_W-1:0]         acc_line        [NLD],
  output logic [NLD-1:0]            acc_miss,
  output logic [NLD-1:0]            acc_pf_hit,
  output logic [NLD-1:0]            dem_hit,
  output logic [NLD-1:0]            pfc_en
);

  // ------------------------------------------------------------------ Cycle 2 -> Cycle 3 Pipeline Registers
  logic [NLD-1:0]             v_q, pf_q, pf_llc_q, prep_q, rep_q, dtlb_ok_q;
  logic [NLD-1:0]             fast_hit_q, utag_v_q, utag_byp_q;
  logic [WAYS-1:0]            utag_hit_oh_q [NLD];
  logic [UTAG_W-1:0]          utag_q        [NLD];
  logic [31:0]                id_q          [NLD];
  logic [31:0]                pc_q          [NLD];
  logic [38:0]                va_q          [NLD];
  logic [LINE_W-1:0]          pa_line_q     [NLD];
  logic [WAYS-1:0]            rd_valid_q    [NLD];
  logic [WAYS-1:0]            rd_pf_q       [NLD];
  logic [WAYS*TAG_W-1:0]      rd_tag_q      [NLD];
  logic                       prev_fill_v_q;
  logic [LINE_W-1:0]          prev_fill_line_q;

  logic [NLD-1:0] c2_enter_s3;
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      c2_enter_s3[i] = c2_slot_valid[i] && (c2_icache_req_s2 != 3'(i)) &&
                       !(c2_slot_replayed[i] && c2_retry_issue[i]);
    end
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      v_q              <= '0;
      pf_q             <= '0;
      pf_llc_q         <= '0;
      prep_q           <= '0;
      rep_q            <= '0;
      dtlb_ok_q        <= '0;
      fast_hit_q       <= '0;
      utag_v_q         <= '0;
      utag_byp_q       <= '0;
      prev_fill_v_q    <= 1'b0;
      prev_fill_line_q <= '0;
    end else begin
      prev_fill_v_q    <= c2_fill_valid;
      prev_fill_line_q <= c2_fill_line;
      for (int i = 0; i < NLD; i++) begin
        v_q[i]        <= c2_enter_s3[i];
        pf_q[i]       <= c2_enter_s3[i] && !c2_slot_replayed[i] && c2_slot_pf[i];
        pf_llc_q[i]   <= c2_slot_pf_llc[i];
        prep_q[i]     <= c2_slot_perf_replay[i];
        rep_q[i]      <= c2_enter_s3[i] && c2_slot_replayed[i];
        // A1-v2: dtlb2dc_ok/pa latched STRICTLY at FF D-pin!
        dtlb_ok_q[i]  <= c2_slot_pa_known[i] ? 1'b1 : dtlb2dc_ok[i];
        fast_hit_q[i] <= c2_enter_s3[i] && !c2_slot_replayed[i] && c2_fast_hit[i];
        utag_v_q[i]   <= c2_slot_utag_v[i];
        utag_byp_q[i] <= c2_slot_utag_byp[i];
      end
    end
  end

  always_ff @(posedge clk) begin
    for (int i = 0; i < NLD; i++) begin
      utag_hit_oh_q[i] <= c2_utag_hit_oh[i];
      utag_q[i]        <= c2_slot_utag[i];
      id_q[i]          <= c2_slot_id[i];
      pc_q[i]          <= c2_slot_pc[i];
      va_q[i]          <= c2_slot_va[i];
      pa_line_q[i]     <= c2_slot_pa_known[i]
                          ? c2_slot_addr_ff[i][PA_BITS-1:OFF_W]
                          : {dtlb2dc_pa[i][PA_BITS-1:12], c2_slot_va[i][11:OFF_W]};
      rd_valid_q[i]    <= c2_rd_valid[i];
      rd_pf_q[i]       <= c2_rd_pf[i];
      rd_tag_q[i]      <= c2_rd_tag[i * WAYS * TAG_W +: WAYS * TAG_W];
    end
  end

  // ------------------------------------------------------------------ Pure-FF Lookup Outputs
  for (genvar i = 0; i < NLD; i++) begin : g_out_ff
    assign s3_lookup_en[i] = v_q[i] && dtlb_ok_q[i] && !rep_q[i];
    assign s3_pf_o[i]      = pf_q[i];
    assign s3_pf_llc_o[i]  = pf_llc_q[i];
    assign s3_lsu_o[i]     = !id_q[i][31];
    assign s3_line_o[i]    = pa_line_q[i];
    assign s3_set_o[i]     = va_q[i][OFF_W +: SET_W];
    assign s3_word_o[i]    = va_q[i][SB_OFF +: WORD_W];
    assign s3_vcolor_o[i]  = va_q[i][13:12];
    assign s3_utag_o[i]    = utag_q[i];
    assign s3_utag_v_o[i]  = utag_v_q[i];
    assign s3_id_o[i]      = id_q[i];
    assign s3_pc_o[i]      = pc_q[i];
    assign s3_va_o[i]      = va_q[i];
  end

  // ------------------------------------------------------------------ Store-first MSHR free budget
  // Decouple load MSHR rank compare from late st_cand_in[0] (when NST==1) via parallel st0/st1 + final 2:1 mux
  logic [CNT_W-1:0] free_m1;
  assign free_m1 = (free_in != '0) ? (free_in - CNT_W'(1)) : '0;

  // ------------------------------------------------------------------ Pure-FF Cycle-3 Track 2 PA Verify
  logic [NLD-1:0]  cand_alloc, alloc_ok, pfc_raw;
  logic [NLD-1:0]  rep_cand_v;
  logic [WAYS-1:0] rep_way_oh [NLD];
  logic [WAYS-1:0] rep_clr_oh [NLD];

  for (genvar i = 0; i < NLD; i++) begin : g_s3
    logic [WAYS-1:0] pa_hit_oh;
    logic            pa_hit_any, normal, dem, wb_byp, prev_fill_same, fr_hit, pf_fill_same;
    logic            utag_match, verified_hit, pfb;
    logic [TAG_W-1:0] tag_s3;

    assign tag_s3 = pa_line_q[i][LINE_W-1 -: TAG_W];
    always_comb begin
      for (int w = 0; w < WAYS; w++) begin
        pa_hit_oh[w] = rd_valid_q[i][w] && (rd_tag_q[i][w * TAG_W +: TAG_W] == tag_s3);
      end
    end
    assign pa_hit_any     = |pa_hit_oh;
    assign lu_way_oh[i]   = pa_hit_oh;
    assign lu_way[i]      = {pa_hit_oh[3] | pa_hit_oh[2], pa_hit_oh[3] | pa_hit_oh[1]};

    assign normal         = v_q[i] && dtlb_ok_q[i] && !rep_q[i] && !pf_q[i];
    assign dem            = normal && !prep_q[i] && !id_q[i][31];
    assign wb_byp         = byp_valid[i] && !find_hit[i];
    assign prev_fill_same = prev_fill_v_q && (prev_fill_line_q == pa_line_q[i]);
    assign fr_hit         = fr_valid && (fr_line == pa_line_q[i]);
    assign pf_fill_same   = prev_fill_same ||
                            (s2f_valid && (s2f_line == pa_line_q[i])) ||
                            fr_hit;

    assign utag_match     = utag_byp_q[i] || (utag_v_q[i] && (utag_hit_oh_q[i] == pa_hit_oh));
    assign verified_hit   = pa_hit_any && utag_match && fast_hit_q[i];
    assign pfb            = |(pa_hit_oh & rd_pf_q[i] & s3_live_pf[i]);

    // Check PA hit FIRST (protects C2->C3 eviction-to-WB race!)
    assign pf_cand[i]      = v_q[i] && pf_q[i] && !byp_valid[i] && !pa_hit_any && !pf_fill_same && !find_hit[i];
    assign pfc_raw[i]      = dem && verified_hit && pfb;
    assign dem_hit[i]      = dem && verified_hit;
    assign acc_miss[i]     = dem && !pa_hit_any && !wb_byp && !prev_fill_same && !fr_hit;
    assign acc_valid[i]    = acc_pf_hit[i] || acc_miss[i];
    assign acc_line[i]     = pa_line_q[i];

    // Both WB hit and arriving fr_word deliver via 1-cycle wb_fwd_q sideband (0 ps on Track 1!)
    assign wb_fwd_en[i]      = normal && !pa_hit_any && (wb_byp || (!prev_fill_same && fr_hit));
    assign wb_fwd_from_fr[i] = normal && !pa_hit_any && !wb_byp && !prev_fill_same && fr_hit;

    // 1RW utag repair request on way mispredict / utag-miss PA-hit (lowest port wins)
    assign rep_cand_v[i] = normal && pa_hit_any && !verified_hit && utag_v_q[i];
    assign rep_way_oh[i] = pa_hit_oh;
    assign rep_clr_oh[i] = utag_hit_oh_q[i] & ~pa_hit_oh;

    // Miss without MSHR entry (after store priority 0; speculative st_cand=0/1 parallel compare when NST==1)
    assign cand_alloc[i] = normal && !pa_hit_any && !wb_byp && !prev_fill_same && !fr_hit && !find_hit[i];
    if (NST == 1) begin : g_rk_nst1
      logic aok_st0, aok_st1;
      if (i == 0) begin : g_rk0
        assign aok_st0 = cand_alloc[0] && (free_in != '0);
        assign aok_st1 = cand_alloc[0] && (free_m1 != '0);
      end else begin : g_rkn
        logic [$clog2(i + 1)-1:0] rank_i;
        ttg_popcount #(.N(i)) u_rk (.bits(cand_alloc[i-1:0]), .count(rank_i));
        assign aok_st0 = cand_alloc[i] && (CNT_W'(rank_i) < free_in);
        assign aok_st1 = cand_alloc[i] && (CNT_W'(rank_i) < free_m1);
      end
      assign alloc_ok[i] = st_cand_in[0] ? aok_st1 : aok_st0;
    end else begin : g_rk_gen
      logic [$clog2(NST + 1)-1:0] st_cand_cnt;
      logic [CNT_W-1:0]           free_after_st;
      ttg_popcount #(.N(NST)) u_st_cnt (.bits(st_cand_in), .count(st_cand_cnt));
      assign free_after_st = (free_in > CNT_W'(st_cand_cnt)) ? (free_in - CNT_W'(st_cand_cnt)) : '0;
      if (i == 0) begin : g_rk0
        assign alloc_ok[0] = cand_alloc[0] && (free_after_st != '0);
      end else begin : g_rkn
        logic [$clog2(i + 1)-1:0] rank_i;
        ttg_popcount #(.N(i)) u_rk (.bits(cand_alloc[i-1:0]), .count(rank_i));
        assign alloc_ok[i] = cand_alloc[i] && (CNT_W'(rank_i) < free_after_st);
      end
    end
    assign mreq_en[i]     = alloc_ok[i];
    assign lu_en[i]       = normal && verified_hit;
    assign byp_and_hit[i] = normal && wb_byp && pa_hit_any;

    always_comb begin
      s3_resp_valid[i]       = v_q[i] && !pf_q[i];
      s3_resp_id[i]          = id_q[i];
      s3_resp_replay[i]      = REPLAY_CONFLICT;
      s3_resp_verify_fail[i] = 1'b1;
      s3_resp_utag_misp[i]   = 1'b0;
      s3_resp_wb_fwd[i]      = 1'b0;
      s3_resp_tlb_cancel[i]  = 1'b0;
      if (v_q[i] && !pf_q[i]) begin
        if (!dtlb_ok_q[i]) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_tlb_cancel[i]  = 1'b1;
        end else if (rep_q[i]) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_replay[i]      = REPLAY_CONFLICT;
        end else if (pa_hit_any) begin
          if (verified_hit) begin
            s3_resp_verify_fail[i] = 1'b0;
            s3_resp_replay[i]      = REPLAY_HIT;
          end else begin
            s3_resp_verify_fail[i] = 1'b1;
            s3_resp_utag_misp[i]   = 1'b1;
            s3_resp_replay[i]      = REPLAY_CONFLICT;
          end
        end else if (wb_byp) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_wb_fwd[i]      = 1'b1;
        end else if (prev_fill_same) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_replay[i]      = REPLAY_CONFLICT;
        end else if (fr_hit) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_wb_fwd[i]      = 1'b1;
        end else if (find_hit[i] || alloc_ok[i]) begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_replay[i]      = REPLAY_MSHR_HIT;
        end else begin
          s3_resp_verify_fail[i] = 1'b1;
          s3_resp_replay[i]      = REPLAY_MSHR_FULL;
        end
      end
    end
  end

  // Lowest-index port winning 1RW utag repair candidate
  always_comb begin
    utag_rep_new = '0;
    for (int i = NLD - 1; i >= 0; i--) begin
      if (rep_cand_v[i]) begin
        utag_rep_new = '{
          valid:   1'b1,
          set_idx: va_q[i][OFF_W +: SET_W],
          way_oh:  rep_way_oh[i],
          clr_oh:  rep_clr_oh[i],
          utag:    utag_q[i]
        };
      end
    end
  end

  // Deduplicate same-line prefetched first-use across ports 0..NLD-1
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      logic dup_pfc;
      dup_pfc = 1'b0;
      for (int k = 0; k < i; k++) begin
        if (pfc_raw[k] && (pa_line_q[k] == pa_line_q[i])) dup_pfc = 1'b1;
      end
      pfc_en[i]     = pfc_raw[i] && !dup_pfc;
      acc_pf_hit[i] = pfc_en[i];
    end
  end
  assign cand_out = cand_alloc;

  logic unused_pa_lo;
  always_comb begin
    unused_pa_lo = 1'b0;
    for (int i = 0; i < NLD; i++) begin
      unused_pa_lo ^= (^c2_slot_addr_ff[i][OFF_W-1:0]) ^ (^dtlb2dc_pa[i][11:0]);
    end
  end
endmodule
`default_nettype wire
