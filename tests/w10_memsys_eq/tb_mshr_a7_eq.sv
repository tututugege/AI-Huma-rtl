`default_nettype none
// W10-B2 (A7) unit test for dcache_mshr + dcache_s2_st dynamic K=8 store-merge pool.
// Verifies:
//   1) Byte-accurate 64B store-merge scoreboard across all 16 MSHR entries & 8 dynamic pool slots;
//   2) Store-pool-full backpressure (REPLAY_MSHR_FULL + cand_out=0) on new store miss AND store hit to load-only MSHR;
//   3) Unblocked store merge into already-dirty MSHR when pool is full (0 pool slots consumed);
//   4) Unblocked load allocation of the remaining 8 load-only MSHRs (16 total MSHRs occupied) while pool is full;
//   5) Pool reclamation on fill_done, zero leak/overflow across 100k cycles!
module tb_mshr_a7_eq;
  import ttg_cfg_pkg::PA_BITS;
  import dcache_pkg::*;
  import memcpu_pkg::*;

  parameter int NCYC = 100000;

  logic clk = 1'b0;
  logic rst_n = 1'b0;

  // MSHR stimulus
  logic                 ax_req_accepted = 1'b0;
  logic [7:0]           ax_req_accepted_id = '0;
  logic                 ax_resp_valid = 1'b0;
  logic [7:0]           ax_resp_id = '0;
  logic [LINE_BITS-1:0] ax_resp_data = '0;
  logic [NSLOT-1:0]     find_en = '0;
  logic [NSLOT-1:0]     find_pf = '0;
  logic [LINE_W-1:0]    find_line   [NSLOT];
  logic [1:0]           find_vcolor [NSLOT];
  logic [NSLOT-1:0]     req_valid = '0;
  logic [NSLOT-1:0]     req_pf = '0;
  logic [NSLOT-1:0]     req_nofill = '0;
  logic [LINE_W-1:0]    req_line    [NSLOT];
  logic [1:0]           req_vcolor  [NSLOT];
  logic [11:0]          req_pc_hash [NSLOT];
  logic [LINE_BITS-1:0]  req_data   [NST];
  logic [LINE_BYTES-1:0] req_strb   [NST];
  logic                 fill_done = 1'b0;
  logic [MSHR_IDW-1:0]  fill_id = '0;
  logic                 probe_valid = 1'b0;
  logic [MSHR_IDW-1:0]  probe_id = '0;
  logic                 probe_done_in = 1'b0;
  logic                 probe_syn_dirty = 1'b0;
  logic                 dirty_evict_valid = 1'b0;
  logic [LINE_W-1:0]    dirty_evict_line = '0;
  logic [MSHR_N-1:0]    wb_has_mask = '0;

  // MSHR outputs
  logic [CNT_W-1:0]         mshr_free;
  logic [ST_POOL_CNT_W-1:0] st_pool_free;
  logic [NSLOT-1:0]         find_hit;
  logic [NST-1:0]           find_st_dirty;
  logic                     release_event;
  logic                     fr_valid, fr_pf, fr_dirty;
  logic [MSHR_IDW-1:0]      fr_id;
  logic [LINE_W-1:0]        fr_line;
  logic [1:0]               fr_vcolor;
  logic [LINE_BITS-1:0]     fr_data;
  logic [MSHR_N-1:0]        mshr_valid_mask, mshr_probe_need_mask;
  logic [LINE_W-1:0]        mshr_line_addr [MSHR_N];
  logic [1:0]               mshr_vcolor    [MSHR_N];
  logic                     ax_req_valid, ax_resp_ready;
  logic [LINE_W-1:0]        ax_req_line;
  logic [MSHR_IDW-1:0]      ax_req_id;
  logic [11:0]              ax_req_pc_hash;

  // dcache_s2_st signals (wired directly to dcache_mshr to test full store backpressure loop!)
  logic [NST-1:0]            st_slot_valid = '0;
  logic [PA_BITS-1:0]        st_slot_addr [NST];
  logic [WAYS-1:0]           st_rd_valid [NST];
  logic [NST*WAYS*TAG_W-1:0] st_rd_tag = '0;
  logic [NST-1:0]            st_resp_valid, st_mreq_en, st_pw_en, st_lu_en, st_mrg_en, st_cand_out;
  logic [1:0]                st_resp_replay [NST], st_pw_way [NST];
  logic [UTAG_W-1:0]         zero_utag [NSLOT];
  always_comb for (int k = 0; k < NSLOT; k++) zero_utag[k] = '0;

  dcache_mshr u_mshr (
    .clk, .rst_n,
    .ax_req_accepted, .ax_req_accepted_id, .ax_resp_valid, .ax_resp_id, .ax_resp_data,
    .find_en, .find_pf, .find_line, .find_vcolor, .find_utag(zero_utag), .find_utag_v('0),
    .req_valid, .req_pf, .req_nofill, .req_line, .req_vcolor, .req_utag(zero_utag), .req_utag_v('0), .req_pc_hash,
    .req_data, .req_strb,
    .fill_done, .fill_id,
    .probe_valid, .probe_id, .probe_done_in, .probe_syn_dirty,
    .dirty_evict_valid, .dirty_evict_line, .wb_has_mask,
    .p3_find_en(1'b0), .p3_find_line('0),
    .free(mshr_free), .st_pool_free(st_pool_free), .find_hit(find_hit), .find_st_dirty(find_st_dirty),
    .p3_find_hit(), .release_event(release_event),
    .fr_valid, .fr_pf, .fr_id, .fr_line, .fr_vcolor, .fr_utag(), .fr_utag_v(), .fr_dirty, .fr_data,
    .mshr_valid_mask, .mshr_probe_need_mask, .mshr_line_addr, .mshr_vcolor,
    .ax_req_valid, .ax_req_line, .ax_req_id, .ax_req_pc_hash, .ax_resp_ready
  );

  dcache_s2_st u_s2_st (
    .slot_valid(st_slot_valid), .slot_replayed('0), .slot_addr(st_slot_addr),
    .retry_issue('0), .rd_valid(st_rd_valid), .rd_tag(st_rd_tag),
    .wb_mrg_ok('0), .wb_mrg_busy('0),
    .find_hit(find_hit[NSLOT-1:NLD]), .find_st_dirty(find_st_dirty),
    .free_in(mshr_free), .st_pool_free_in(st_pool_free),
    .syn_blocks_banks(1'b0), .fr_valid(1'b0), .fr_line('0),
    .resp_valid(st_resp_valid), .resp_replay(st_resp_replay),
    .mreq_en(st_mreq_en), .pw_en(st_pw_en), .pw_way(st_pw_way),
    .lu_en(st_lu_en), .mrg_en(st_mrg_en), .cand_out(st_cand_out)
  );

  always #5 clk = ~clk;

  logic [63:0] rng = 64'hA700_BEEF_5678_1234;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  // Golden byte-level scoreboard keyed by line address (0..31)
  localparam int NLINES = 32;
  logic [LINE_BITS-1:0]  sb_base_data [NLINES];
  logic [LINE_BITS-1:0]  sb_mrg_data  [NLINES];
  logic [LINE_BYTES-1:0] sb_mrg_strb  [NLINES];
  logic                  sb_dirty     [NLINES];

  // Track L2 inflight ARs (latency >= 2)
  logic [MSHR_N-1:0]     l2_inf = '0;
  int                    l2_age [MSHR_N];
  logic [LINE_BITS-1:0]  l2_rdat [MSHR_N];
  // 1-cycle delayed fill_done (models dcache_s1 -> dcache_s2_fill)
  logic                  s2f_v = 1'b0;
  logic [MSHR_IDW-1:0]   s2f_id = '0;
  logic [LINE_W-1:0]     s2f_line = '0;
  logic                  s2f_dirty = 1'b0;
  logic [LINE_BITS-1:0]  s2f_data = '0;

  int n_fills = 0, n_dirty_fills = 0, n_clean_fills = 0;
  int n_pool_full_new_rej = 0, n_pool_full_ld_rej = 0, n_pool_full_dirty_hit = 0;
  int n_pool_full_ld_alloc = 0, n_all16_full = 0;
  int l2_rr = 0;

  initial begin
    for (int i = 0; i < NLINES; i++) begin
      for (int b = 0; b < LINE_BYTES; b++) sb_base_data[i][8*b +: 8] = 8'(i ^ (b * 3));
      sb_mrg_data[i] = '0; sb_mrg_strb[i] = '0; sb_dirty[i] = 1'b0;
    end
    for (int k = 0; k < NSLOT; k++) begin
      find_line[k] = '0; find_vcolor[k] = '0;
      req_line[k] = '0; req_vcolor[k] = '0; req_pc_hash[k] = '0;
    end
    for (int p = 0; p < NST; p++) begin
      req_data[p] = '0; req_strb[p] = '0; st_slot_addr[p] = '0; st_rd_valid[p] = '0;
    end
    for (int e = 0; e < MSHR_N; e++) begin l2_age[e] = 0; l2_rdat[e] = '0; end

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1, r2;
      int free_left;
      logic heavy_hold;
      logic [MSHR_IDW-1:0] cap_acc_id;
      logic [LINE_W-1:0]   cap_acc_line;
      #1; // Let post-posedge NBA updates settle before sampling MSHR state
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();
      // Periodically hold fills for 28 cycles to drive store pool to 8/8 AND all 16 MSHRs to 16/16!
      heavy_hold = ((cyc % 96) >= 20 && (cyc % 96) < 48);

      // 1) Drive AXI accept & AXI response (latency >= 2)
      ax_req_accepted    = 1'b0;
      ax_req_accepted_id = '0;
      ax_resp_valid      = 1'b0;
      ax_resp_id         = '0;
      ax_resp_data       = '0;

      // Pick an eligible L2 response (round-robin so dirty & clean entries drain fairly)
      if (!heavy_hold || r0[0]) begin
        for (int k = 0; k < MSHR_N; k++) begin
          int e;
          e = (l2_rr + k) % MSHR_N;
          if (l2_inf[e] && l2_age[e] >= 2) begin
            ax_resp_valid = 1'b1;
            ax_resp_id    = 8'(e);
            ax_resp_data  = l2_rdat[e];
            l2_rr         = (e + 1) % MSHR_N;
            break;
          end
        end
      end

      // Drive 3-color probe completion for any needing entry
      probe_valid     = 1'b0;
      probe_id        = '0;
      probe_done_in   = 1'b0;
      probe_syn_dirty = 1'b0;
      for (int e = 0; e < MSHR_N; e++) begin
        if (mshr_probe_need_mask[e]) begin
          probe_valid   = 1'b1;
          probe_id      = MSHR_IDW'(e);
          probe_done_in = 1'b1;
          break;
        end
      end

      // Drive fill_done from previous cycle's captured s2f
      fill_done = s2f_v;
      fill_id   = s2f_id;

      // 2) Drive find_en / find_line for loads (0..3) and store (NLD=4)
      find_en       = '0;
      find_pf       = '0;
      st_slot_valid = '0;
      for (int i = 0; i < NLD; i++) begin
        if (r0[4 + i]) begin
          find_en[i]     = 1'b1;
          find_line[i]   = LINE_W'(r1[5*i +: 5]);
          find_vcolor[i] = 2'd0;
        end
      end
      // Store slot (port 0 = slot NLD): heavy during hold (saturate pool 8/8), moderate during drain (verify dirty fills)
      if (heavy_hold ? (r0[8] || r0[9]) : (r0[8] && r0[9])) begin
        logic [4:0] sln;
        sln             = r1[24:20];
        find_en[NLD]    = 1'b1;
        find_line[NLD]  = LINE_W'(sln);
        find_vcolor[NLD]= 2'd0;
        st_slot_valid[0]= 1'b1;
        st_slot_addr[0] = {LINE_W'(sln), 6'd0};
      end

      #1; // Let Phase A (find_hit, find_st_dirty, mshr_free, st_pool_free) & dcache_s2_st settle!

      // Compute load allocations AFTER store priority-0 (A1-v2: dcache_s2_st allocates first)
      free_left = int'(mshr_free) - (st_cand_out[0] ? 1 : 0);
      if (free_left < 0) free_left = 0;
      req_valid  = '0;
      req_pf     = '0;
      req_nofill = '0;
      for (int i = 0; i < NLD; i++) begin
        if (find_en[i] && !(s2f_v && (find_line[i] == s2f_line)) && !(fr_valid && (find_line[i] == fr_line))) begin
          if (find_hit[i]) begin
            // Merge into existing MSHR
          end else if (free_left > 0) begin
            req_valid[i]  = 1'b1;
            req_line[i]   = find_line[i];
            req_vcolor[i] = 2'd0;
            free_left--;
            if (st_pool_free == '0) n_pool_full_ld_alloc++;
          end
        end
      end

      #1; // Let req_valid settle

      // Check store decision from dcache_s2_st (skip line matching s2f_v/fr_valid)
      if (st_slot_valid[0] && !(s2f_v && (find_line[NLD] == s2f_line)) && !(fr_valid && (find_line[NLD] == fr_line))) begin
        if (st_pool_free == '0) begin
          if (!find_hit[NLD]) begin
            if (st_mreq_en[0] || st_cand_out[0] || st_resp_replay[0] !== REPLAY_MSHR_FULL) begin
              $display("FAIL A7 POOL FULL NEW STORE cyc=%0d mreq=%b cand=%b rep=%0d",
                       cyc, st_mreq_en[0], st_cand_out[0], st_resp_replay[0]);
              $fatal(1);
            end
            n_pool_full_new_rej++;
          end else if (!find_st_dirty[0]) begin
            if (st_mreq_en[0] || st_resp_replay[0] !== REPLAY_MSHR_FULL) begin
              $display("FAIL A7 POOL FULL LOAD-ONLY MERGE cyc=%0d mreq=%b rep=%0d",
                       cyc, st_mreq_en[0], st_resp_replay[0]);
              $fatal(1);
            end
            n_pool_full_ld_rej++;
          end else begin
            if (!st_mreq_en[0] || st_resp_replay[0] !== REPLAY_HIT) begin
              $display("FAIL A7 POOL FULL DIRTY MERGE SHOULD PASS cyc=%0d mreq=%b rep=%0d",
                       cyc, st_mreq_en[0], st_resp_replay[0]);
              $fatal(1);
            end
            n_pool_full_dirty_hit++;
          end
        end

        if (st_mreq_en[0]) begin
          logic [4:0] sln;
          logic [LINE_BYTES-1:0] sb;
          logic [LINE_BITS-1:0]  sd;
          sln = find_line[NLD][4:0];
          sb  = {r2[31:0], r1[63:32]};
          if (sb == '0) sb = 64'h1;
          sd  = {8{r2 ^ {32'(cyc), 32'(sln)}}};
          req_valid[NLD]  = 1'b1;
          req_line[NLD]   = find_line[NLD];
          req_vcolor[NLD] = 2'd0;
          req_data[0]     = sd;
          req_strb[0]     = sb;
          // Update golden store scoreboard
          sb_dirty[sln] = 1'b1;
          for (int b = 0; b < LINE_BYTES; b++) begin
            if (sb[b]) begin
              sb_mrg_strb[sln][b]          = 1'b1;
              sb_mrg_data[sln][8*b +: 8]   = sd[8*b +: 8];
            end
          end
        end
      end

      // Accept AXI AR if valid (capture best1 id/line BEFORE asserting ax_req_accepted, which advances ax_req to best2!)
      cap_acc_id   = ax_req_id;
      cap_acc_line = ax_req_line;
      if (ax_req_valid && (r0[11] || r0[12])) begin
        ax_req_accepted    = 1'b1;
        ax_req_accepted_id = {4'd0, cap_acc_id};
      end

      #1; // Check final cycle outputs & scoreboard before posedge!
      if ($countones(mshr_valid_mask) == MSHR_N) n_all16_full++;

      // Verify s2f fill data against golden scoreboard!
      if (s2f_v) begin
        logic [4:0] fln;
        logic [LINE_BITS-1:0] exp_data;
        fln      = s2f_line[4:0];
        exp_data = sb_base_data[fln];
        if (sb_dirty[fln]) begin
          for (int b = 0; b < LINE_BYTES; b++) begin
            if (sb_mrg_strb[fln][b]) exp_data[8*b +: 8] = sb_mrg_data[fln][8*b +: 8];
          end
        end
        if (s2f_dirty !== sb_dirty[fln] || s2f_data !== exp_data) begin
          $display("FAIL FILL DATA MISMATCH cyc=%0d id=%0d line=%0d dirty(got=%b exp=%b) data0(got=%h exp=%h)",
                   cyc, s2f_id, fln, s2f_dirty, sb_dirty[fln], s2f_data[63:0], exp_data[63:0]);
          $fatal(1);
        end
        // Reset line scoreboard on fill install
        sb_dirty[fln]    = 1'b0;
        sb_mrg_strb[fln] = '0;
        sb_mrg_data[fln] = '0;
        n_fills++;
        if (s2f_dirty) n_dirty_fills++; else n_clean_fills++;
      end

      // Track L2 inflight queue updates for next cycle
      if (ax_resp_valid && ax_resp_ready) begin
        l2_inf[ax_resp_id[MSHR_IDW-1:0]] = 1'b0;
        l2_age[ax_resp_id[MSHR_IDW-1:0]] = 0;
      end
      for (int e = 0; e < MSHR_N; e++) begin
        if (l2_inf[e]) l2_age[e]++;
      end
      if (ax_req_accepted) begin
        l2_inf[cap_acc_id]  = 1'b1;
        l2_age[cap_acc_id]  = 0;
        l2_rdat[cap_acc_id] = sb_base_data[cap_acc_line[4:0]];
      end

      // Capture next s2f snapshot (only when !s2f_v && fr_valid && !heavy_hold)
      if (!s2f_v && fr_valid && !heavy_hold) begin
        s2f_v     = 1'b1;
        s2f_id    = fr_id;
        s2f_line  = fr_line;
        s2f_dirty = fr_dirty;
        s2f_data  = fr_data;
      end else begin
        s2f_v = 1'b0;
      end

      @(posedge clk);
    end

    if (n_dirty_fills < 1000 || n_clean_fills < 1000 ||
        n_pool_full_new_rej < 100 || n_pool_full_ld_rej < 20 ||
        n_pool_full_dirty_hit < 50 || n_pool_full_ld_alloc < 50 || n_all16_full < 20) begin
      $display("FAIL INSUFFICIENT A7 COVERAGE dirty=%0d clean=%0d rej_new=%0d rej_ld=%0d hit_dirty=%0d ld_alloc=%0d all16=%0d",
               n_dirty_fills, n_clean_fills, n_pool_full_new_rej, n_pool_full_ld_rej,
               n_pool_full_dirty_hit, n_pool_full_ld_alloc, n_all16_full);
      $fatal(1);
    end
    $display("PASS tb_mshr_a7_eq (%0d cyc: fills=%0d (dirty=%0d clean=%0d) | pool_full: rej_new=%0d rej_ld=%0d hit_dirty=%0d ld_alloc=%0d all16=%0d)",
             NCYC, n_fills, n_dirty_fills, n_clean_fills,
             n_pool_full_new_rej, n_pool_full_ld_rej, n_pool_full_dirty_hit, n_pool_full_ld_alloc, n_all16_full);
    $finish;
  end
endmodule
`default_nettype wire
