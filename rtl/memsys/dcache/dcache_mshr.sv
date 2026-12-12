`default_nettype none
// Ref: MemSubSystem/MSHR.cpp  class MSHR (comb_inputs_axi, comb_outputs_dcache, comb_inputs_dcache, ...)
// Miss status holding registers: 8 entries {valid, issued, line, merged-store dirty/data/strobe} + one AXI response
// hold slot.  Tick order (merged from the C++ in-place `nxt` updates):
//   A: an AXI accept marks the entry issued; an R response is taken into the hold slot when it is free and matches
//      an issued entry; find/free/fill_req are read from this state.
//   B: the fill acknowledge releases the hold slot's entry; requests allocate / merge (dcache_mshr_alloc); the AXI
//      request and ready outputs come from the final state (an entry allocated this tick can already be sent).
// mshr_count of the C++ equals popcount(valid) and is not kept.
module dcache_mshr
  import dcache_pkg::*;
(
  input  logic                 clk,
  input  logic                 rst_n,
  // AXI read master inputs
  input  logic                 ax_req_accepted,
  input  logic [7:0]           ax_req_accepted_id,
  input  logic                 ax_resp_valid,
  input  logic [7:0]           ax_resp_id,
  input  logic [LINE_BITS-1:0] ax_resp_data,
  // from stage 2 / the slot registers
  input  logic [NSLOT-1:0]     find_en,                 // granted slots (lookup of the line)
  input  logic [NSLOT-1:0]     find_pf,                 // lookups of prefetch probes (no promotion)
  input  logic [LINE_W-1:0]    find_line  [NSLOT],
  input  logic [NSLOT-1:0]     req_valid,               // allocate / merge request
  input  logic [NSLOT-1:0]     req_pf,                  // request of a prefetch probe
  input  logic [NSLOT-1:0]     req_nofill,              // ... that only goes to the LLC
  input  logic [LINE_W-1:0]    req_line   [NSLOT],
  input  logic [11:0]          req_pc_hash [NSLOT],     // EXP-058: 12-bit load PC hash -> LLC Bingo
  // store requests (ports NLD..) merge their word; load requests only allocate
  input  logic [WORD_W-1:0]    req_word   [NST],
  input  logic [DW-1:0]          req_data   [NST],
  input  logic [SBW-1:0]           req_strb   [NST],
  input  st2_t                 req_l2     [NST],
  input  logic                 fill_done,
  input  logic [MSHR_IDW-1:0]  fill_id,
  // to stage 1/2
  output logic [CNT_W-1:0]     free,
  output logic [NSLOT-1:0]     find_hit,
  output logic                 release_event,           // an LLC-only prefetch entry was released this tick
  output logic                 fr_valid,
  output logic                 fr_pf,
  output logic [MSHR_IDW-1:0]  fr_id,
  output logic [LINE_W-1:0]    fr_line,
  output logic                 fr_dirty,
  output logic [LINE_BITS-1:0] fr_data,
  // AXI read master outputs (after the whole tick)
  output logic                 ax_req_valid,
  output logic [LINE_W-1:0]    ax_req_line,
  output logic [MSHR_IDW-1:0]  ax_req_id,
  output logic [11:0]          ax_req_pc_hash,
  output logic                 ax_resp_ready
);

  // ---------------------------------------------------------------- state
  logic [MSHR_N-1:0]    valid_q, issued_q, mdirty_q, pf_q, nofill_q;
  logic [LINE_W-1:0]    line_q  [MSHR_N];
  logic [11:0]          pc_hash_q [MSHR_N];
  logic [LINE_BITS-1:0] mdata_q [MSHR_N];
  logic [LINE_BITS/8-1:0] mstrb_q [MSHR_N];            // per byte
  logic                 hold_valid_q;
  logic [MSHR_IDW-1:0]  hold_id_q;
  logic [LINE_BITS-1:0] hold_data_q;
  // S2->S3 miss-only pipeline register (cuts S2 Tag->u_hit->mreq_en from S3 u_alloc->mdata_q)
  logic [NSLOT-1:0]     pipe_valid_q, pipe_pf_q, pipe_nofill_q;
  logic [LINE_W-1:0]    pipe_line_q    [NSLOT];
  logic [11:0]          pipe_pc_hash_q [NSLOT];
  logic [WORD_W-1:0]    pipe_word_q    [NST];
  logic [DW-1:0]        pipe_data_q    [NST];
  logic [SBW-1:0]       pipe_strb_q    [NST];
  st2_t                 pipe_l2_q      [NST];

  // ---------------------------------------------------------------- A: AXI accept / response
  logic [MSHR_N-1:0] issued_a, rsel, valid_a, rel_nf, pf_a, nofill_a, promo_a;
  logic              take_h, take_nf;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      issued_a[e] = issued_q[e] || (ax_req_accepted && ax_req_accepted_id == 8'(e) && valid_q[e]);
      rsel[e]     = ax_resp_id == 8'(e);
    end
    // an LLC-only prefetch response is consumed and dropped: its entry is released at once (no hold slot, no fill)
    take_nf       = !hold_valid_q && ax_resp_valid && |(rsel & valid_q & issued_a & nofill_q);
    take_h        = !hold_valid_q && ax_resp_valid && |(rsel & valid_q & issued_a & ~nofill_q);
    rel_nf        = take_nf ? (rsel & valid_q & issued_a & nofill_q) : '0;
    valid_a       = valid_q & ~rel_nf;
    release_event = take_nf;
  end

  // free count (conservatively reserves 1 slot per valid S2->S3 pipe_req), find, fill request
  logic [MSHR_IDW:0]           n_valid;
  logic [$clog2(NSLOT+1)-1:0]  n_pipe;
  logic [CNT_W-1:0]            used_tot;
  ttg_popcount #(.N(MSHR_N)) u_cnt  (.bits(valid_a),      .count(n_valid));
  ttg_popcount #(.N(NSLOT))  u_pcnt (.bits(pipe_valid_q), .count(n_pipe));
  assign used_tot = CNT_W'(n_valid) + CNT_W'(n_pipe);
  assign free     = (used_tot >= CNT_W'(MSHR_N)) ? '0 : (CNT_W'(MSHR_N) - used_tot);

  logic [MSHR_N-1:0] find_oh [NSLOT];
  logic [NSLOT-1:0]  pipe_hit [NSLOT];
  logic [NSLOT-1:0]  pipe_promo, pipe_pf_a, pipe_nofill_a;
  logic              pipe_match_hold;
  always_comb begin
    promo_a    = '0;
    pipe_promo = '0;
    for (int k = 0; k < NSLOT; k++) begin
      find_oh[k]  = '0;
      pipe_hit[k] = '0;
      for (int e = 0; e < MSHR_N; e++) if (find_en[k] && valid_a[e] && line_q[e] == find_line[k]) begin
        find_oh[k][e] = 1'b1;
        // a demand request that finds an in-flight prefetch makes it a normal miss (it must fill the L1D)
        if (!find_pf[k]) promo_a[e] = 1'b1;
      end
      for (int p = 0; p < NSLOT; p++) if (find_en[k] && pipe_valid_q[p] && pipe_line_q[p] == find_line[k]) begin
        pipe_hit[k][p] = 1'b1;
        if (!find_pf[k]) pipe_promo[p] = 1'b1;
      end
      find_hit[k] = (|find_oh[k]) || (|pipe_hit[k]);
    end
    pf_a          = pf_q & ~promo_a;
    nofill_a      = nofill_q & ~promo_a;
    pipe_pf_a     = pipe_pf_q & ~pipe_promo;
    pipe_nofill_a = pipe_nofill_q & ~pipe_promo;
    // Defer fill release by 1 cycle if S2->S3 pipe holds a pending request for the filling line
    // so any store bytes merge into the MSHR entry cleanly before filling L1D.
    // fr_* is driven purely from registered hold_*_q (1-cycle register on AXI R response -> cuts take_h off S1/SWB).
    pipe_match_hold = 1'b0;
    for (int p = 0; p < NSLOT; p++) begin
      if (pipe_valid_q[p] && pipe_line_q[p] == line_q[hold_id_q]) pipe_match_hold = 1'b1;
    end
    fr_valid = hold_valid_q && !pipe_match_hold;
    fr_id    = hold_id_q;
    fr_pf    = pf_a[hold_id_q];
    fr_line  = line_q[hold_id_q];
    fr_dirty = mdirty_q[hold_id_q];
    fr_data  = hold_data_q;
    // merged store bytes of the entry overwrite the returned line
    for (int b = 0; b < LINE_BITS / 8; b++) if (mstrb_q[hold_id_q][b]) fr_data[8*b +: 8] = mdata_q[hold_id_q][8*b +: 8];
  end

  // ---------------------------------------------------------------- B: release, allocate / merge (from S3 pipe_q)
  // Decouple exist_oh and u_alloc from rel/done_ok: pipe_match_hold guarantees no pipe_req_q matches hold_id_q
  // when done_ok=1, and free already excludes hold_id_q, so u_alloc allocates from valid_a (0-cycle change).
  logic [MSHR_N-1:0] rel, valid_af, alloc_en;
  logic [MSHR_N-1:0] exist_oh [NSLOT];
  logic [MSHR_N-1:0] tgt [NSLOT];
  logic [LINE_W-1:0] alloc_line [MSHR_N];
  logic              done_ok;
  always_comb begin
    done_ok = fill_done && hold_valid_q && !pipe_match_hold &&
              (hold_id_q == fill_id) && valid_q[fill_id] && issued_a[fill_id];
    for (int e = 0; e < MSHR_N; e++) rel[e] = done_ok && fill_id == MSHR_IDW'(e);
    valid_af = valid_a & ~rel;
    for (int k = 0; k < NSLOT; k++) begin
      exist_oh[k] = '0;
      for (int e = 0; e < MSHR_N; e++) begin
        if (pipe_valid_q[k] && valid_a[e] && line_q[e] == pipe_line_q[k]) exist_oh[k][e] = 1'b1;
      end
    end
  end
  dcache_mshr_alloc u_alloc (
    .ent_valid(valid_a), .exist_oh(exist_oh), .req_valid(pipe_valid_q), .req_line(pipe_line_q),
    .tgt(tgt), .alloc_en(alloc_en), .alloc_line(alloc_line)
  );

  // Pre-expand each S3 store port's word(s) to a 512b line image & 64b byte mask ONCE (in parallel with u_alloc!)
  logic [LINE_BITS-1:0]   st_line_data [NST];
  logic [LINE_BITS/8-1:0] st_line_strb [NST];
  always_comb begin
    for (int p = 0; p < NST; p++) begin
      st_line_data[p] = '0;
      st_line_strb[p] = '0;
      for (int w = 0; w < DWORDS; w++) begin
        if (pipe_word_q[p] == WORD_W'(w)) begin
          for (int b = 0; b < SBW; b++) if (pipe_strb_q[p][b]) begin
            st_line_data[p][(w * SBW + b) * 8 +: 8] = pipe_data_q[p][8 * b +: 8];
            st_line_strb[p][w * SBW + b]            = 1'b1;
          end
        end
        if (pipe_l2_q[p].word == WORD_W'(w)) begin
          for (int b = 0; b < SBW; b++) if (pipe_l2_q[p].strb[b]) begin
            st_line_data[p][(w * SBW + b) * 8 +: 8] = pipe_l2_q[p].data[8 * b +: 8];
            st_line_strb[p][w * SBW + b]            = 1'b1;
          end
        end
      end
    end
  end

  // merged store data of every entry after this tick's store requests (flat per-byte priority mux, NST=3)
  logic [MSHR_N-1:0]    mdirty_d;
  logic [LINE_BITS-1:0] mdata_d [MSHR_N];
  logic [LINE_BITS/8-1:0] mstrb_d [MSHR_N];
  logic [MSHR_N-1:0]    mupd;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      logic [NST-1:0]         en_e;
      logic [LINE_BITS/8-1:0] p_strb [NST];
      logic [LINE_BITS/8-1:0] base_strb;
      logic [LINE_BITS-1:0]   base_data;
      base_strb = alloc_en[e] ? '0 : mstrb_q[e];
      base_data = alloc_en[e] ? '0 : mdata_q[e];
      for (int p = 0; p < NST; p++) begin
        en_e[p]   = tgt[NLD+p][e];
        p_strb[p] = {LINE_BITS/8{en_e[p]}} & st_line_strb[p];
      end
      mstrb_d[e] = base_strb | p_strb[0] | p_strb[1] | p_strb[2];
      for (int b = 0; b < LINE_BITS / 8; b++) begin
        if (p_strb[2][b])      mdata_d[e][8*b +: 8] = st_line_data[2][8*b +: 8];
        else if (p_strb[1][b]) mdata_d[e][8*b +: 8] = st_line_data[1][8*b +: 8];
        else if (p_strb[0][b]) mdata_d[e][8*b +: 8] = st_line_data[0][8*b +: 8];
        else                   mdata_d[e][8*b +: 8] = base_data[8*b +: 8];
      end
      mdirty_d[e] = (|en_e) ? 1'b1 : (alloc_en[e] ? 1'b0 : mdirty_q[e]);
      mupd[e]     = alloc_en[e] || (|en_e);
    end
  end

  // prefetch flags after this tick: a new entry takes those of its request; a demand request merging into an entry
  // promotes it
  logic [MSHR_N-1:0] pf_d, nofill_d, promo_b;
  logic [11:0]       pc_hash_d [MSHR_N];
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      pf_d[e]      = pf_a[e];
      nofill_d[e]  = nofill_a[e];
      pc_hash_d[e] = alloc_en[e] ? 12'd0 : pc_hash_q[e];
      promo_b[e]   = 1'b0;
      for (int j = NSLOT - 1; j >= 0; j--) if (tgt[j][e] && pipe_valid_q[j]) begin
        if (alloc_en[e]) begin
          pf_d[e]      = pipe_pf_a[j];
          nofill_d[e]  = pipe_nofill_a[j];
          pc_hash_d[e] = pipe_pc_hash_q[j];
        end
        if (!pipe_pf_a[j]) promo_b[e] = 1'b1;
      end
      if (promo_b[e]) begin
        pf_d[e]     = 1'b0;
        nofill_d[e] = 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------- AXI outputs (decoupled from stage-2 alloc/fill)
  logic [MSHR_N-1:0] valid_d, issued_d, send_in, send_dem_oh, send_any_oh, send_oh;
  logic              send_dem_any, send_any, hold_valid_b;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      valid_d[e]  = valid_af[e] || alloc_en[e];
      issued_d[e] = (issued_a[e] && !rel[e] && !rel_nf[e]) && !alloc_en[e];
    end
    send_in      = valid_a & ~issued_a;
    hold_valid_b = (hold_valid_q && !done_ok) || take_h;
  end
  // Run demand-only and all-entry first_set in parallel (demand misses go out before prefetches)
  ttg_first_set #(.N(MSHR_N)) u_send_dem (.req(send_in & ~pf_a), .onehot(send_dem_oh), .any(send_dem_any));
  ttg_first_set #(.N(MSHR_N)) u_send_any (.req(send_in),         .onehot(send_any_oh), .any(send_any));
  assign send_oh = send_dem_any ? send_dem_oh : send_any_oh;
  ttg_onehot_mux #(.N(MSHR_N), .W(LINE_W)) u_ax_line (.sel(send_oh), .data(line_q),    .out(ax_req_line));
  ttg_onehot_mux #(.N(MSHR_N), .W(12))     u_ax_pc   (.sel(send_oh), .data(pc_hash_q), .out(ax_req_pc_hash));
  ttg_onehot_to_idx #(.N(MSHR_N), .IDXW(MSHR_IDW)) u_ax_id (.onehot(send_oh), .idx(ax_req_id));
  always_comb begin
    ax_req_valid  = send_any;
    ax_resp_ready = ax_resp_valid ? (take_h || take_nf) : !hold_valid_q;
  end

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q       <= '0;
      issued_q      <= '0;
      pf_q          <= '0;
      nofill_q      <= '0;
      hold_valid_q  <= 1'b0;
      pipe_valid_q  <= '0;
      pipe_pf_q     <= '0;
      pipe_nofill_q <= '0;
    end else begin
      valid_q       <= valid_d;
      issued_q      <= issued_d;
      pf_q          <= pf_d;
      nofill_q      <= nofill_d;
      hold_valid_q  <= hold_valid_b;
      pipe_valid_q  <= req_valid;
      for (int k = 0; k < NSLOT; k++) if (req_valid[k]) begin
        pipe_pf_q[k]     <= req_pf[k];
        pipe_nofill_q[k] <= req_nofill[k];
      end
    end
  end

  // entry payload (written on allocation / merge; the line address and hold data/id are only read while valid)
  always_ff @(posedge clk) begin
    for (int e = 0; e < MSHR_N; e++) begin
      if (alloc_en[e]) begin
        line_q[e]    <= alloc_line[e];
        pc_hash_q[e] <= pc_hash_d[e];
      end
      if (mupd[e]) begin
        mdirty_q[e] <= mdirty_d[e];
        mdata_q[e]  <= mdata_d[e];
        mstrb_q[e]  <= mstrb_d[e];
      end
    end
    if (take_h) begin
      hold_id_q   <= ax_resp_id[MSHR_IDW-1:0];
      hold_data_q <= ax_resp_data;
    end
    for (int k = 0; k < NSLOT; k++) if (req_valid[k]) begin
      pipe_line_q[k]    <= req_line[k];
      pipe_pc_hash_q[k] <= req_pc_hash[k];
    end
    for (int p = 0; p < NST; p++) if (req_valid[NLD+p]) begin
      pipe_word_q[p] <= req_word[p];
      pipe_data_q[p] <= req_data[p];
      pipe_strb_q[p] <= req_strb[p];
      pipe_l2_q[p]   <= req_l2[p];
    end
  end

endmodule
`default_nettype wire
