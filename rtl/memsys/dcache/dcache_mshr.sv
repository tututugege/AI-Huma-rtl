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

  // ---------------------------------------------------------------- A: AXI accept / response
  logic [MSHR_N-1:0] issued_a, rsel, valid_a, rel_nf, pf_a, nofill_a, promo_a;
  logic              take_h, take_nf, hold_valid_a;
  logic [MSHR_IDW-1:0]  hold_id_a;
  logic [LINE_BITS-1:0] hold_data_a;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      issued_a[e] = issued_q[e] || (ax_req_accepted && ax_req_accepted_id == 8'(e) && valid_q[e]);
      rsel[e]     = ax_resp_id == 8'(e);
    end
    // an LLC-only prefetch response is consumed and dropped: its entry is released at once (no hold slot, no fill)
    take_nf      = !hold_valid_q && ax_resp_valid && |(rsel & valid_q & issued_a & nofill_q);
    take_h       = !hold_valid_q && ax_resp_valid && |(rsel & valid_q & issued_a & ~nofill_q);
    rel_nf       = take_nf ? (rsel & valid_q & issued_a & nofill_q) : '0;
    valid_a      = valid_q & ~rel_nf;
    release_event = take_nf;
    hold_valid_a = hold_valid_q || take_h;
    hold_id_a    = take_h ? ax_resp_id[MSHR_IDW-1:0] : hold_id_q;
    hold_data_a  = take_h ? ax_resp_data : hold_data_q;
  end

  // free count, find, fill request
  logic [MSHR_IDW:0] n_valid;
  ttg_popcount #(.N(MSHR_N)) u_cnt (.bits(valid_a), .count(n_valid));
  assign free = CNT_W'(MSHR_N) - CNT_W'(n_valid);

  logic [MSHR_N-1:0] find_oh [NSLOT];
  always_comb begin
    promo_a = '0;
    for (int k = 0; k < NSLOT; k++) begin
      find_oh[k] = '0;
      for (int e = 0; e < MSHR_N; e++) if (find_en[k] && valid_a[e] && line_q[e] == find_line[k]) begin
        find_oh[k][e] = 1'b1;
        // a demand request that finds an in-flight prefetch makes it a normal miss (it must fill the L1D)
        if (!find_pf[k]) promo_a[e] = 1'b1;
      end
      find_hit[k] = |find_oh[k];
    end
    pf_a     = pf_q & ~promo_a;
    nofill_a = nofill_q & ~promo_a;
    fr_valid = hold_valid_a;
    fr_id    = hold_id_a;
    fr_pf    = pf_a[hold_id_a];
    fr_line  = line_q[hold_id_a];
    fr_dirty = mdirty_q[hold_id_a];
    fr_data  = hold_data_a;
    // merged store bytes of the entry overwrite the returned line
    for (int b = 0; b < LINE_BITS / 8; b++) if (mstrb_q[hold_id_a][b]) fr_data[8*b +: 8] = mdata_q[hold_id_a][8*b +: 8];
  end

  // ---------------------------------------------------------------- B: release, allocate / merge
  logic [MSHR_N-1:0] rel, valid_af, alloc_en;
  logic [MSHR_N-1:0] exist_oh [NSLOT];
  logic [MSHR_N-1:0] tgt [NSLOT];
  logic [LINE_W-1:0] alloc_line [MSHR_N];
  logic              done_ok;
  always_comb begin
    done_ok = fill_done && hold_valid_a && hold_id_a == fill_id && valid_q[fill_id] && issued_a[fill_id];
    for (int e = 0; e < MSHR_N; e++) rel[e] = done_ok && fill_id == MSHR_IDW'(e);
    valid_af = valid_a & ~rel;
    for (int k = 0; k < NSLOT; k++) exist_oh[k] = find_oh[k] & ~rel;
  end
  dcache_mshr_alloc u_alloc (
    .ent_valid(valid_af), .exist_oh(exist_oh), .req_valid(req_valid), .req_line(req_line),
    .tgt(tgt), .alloc_en(alloc_en), .alloc_line(alloc_line)
  );

  // Pre-expand each store port's word(s) to a 512b line image & 64b byte mask ONCE (in parallel with u_alloc!)
  logic [LINE_BITS-1:0]   st_line_data [NST];
  logic [LINE_BITS/8-1:0] st_line_strb [NST];
  always_comb begin
    for (int p = 0; p < NST; p++) begin
      st_line_data[p] = '0;
      st_line_strb[p] = '0;
      for (int b = 0; b < SBW; b++) if (req_strb[p][b]) begin
        st_line_data[p][(req_word[p] * SBW + b) * 8 +: 8] = req_data[p][8*b +: 8];
        st_line_strb[p][req_word[p] * SBW + b]            = 1'b1;
      end
      for (int b = 0; b < SBW; b++) if (req_l2[p].strb[b]) begin
        st_line_data[p][(req_l2[p].word * SBW + b) * 8 +: 8] = req_l2[p].data[8*b +: 8];
        st_line_strb[p][req_l2[p].word * SBW + b]            = 1'b1;
      end
    end
  end

  // merged store data of every entry after this tick's store requests (store ports are request ports NLD..NSLOT-1)
  logic [MSHR_N-1:0]    mdirty_d;
  logic [LINE_BITS-1:0] mdata_d [MSHR_N];
  logic [LINE_BITS/8-1:0] mstrb_d [MSHR_N];
  logic [MSHR_N-1:0]    mupd;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      logic [NST-1:0] en_e;
      mdirty_d[e] = alloc_en[e] ? 1'b0 : mdirty_q[e];
      mdata_d[e]  = alloc_en[e] ? '0 : mdata_q[e];
      mstrb_d[e]  = alloc_en[e] ? '0 : mstrb_q[e];
      mupd[e]     = alloc_en[e];
      for (int p = 0; p < NST; p++) en_e[p] = tgt[NLD+p][e];
      for (int p = 0; p < NST; p++) begin
        if (en_e[p]) begin
          mstrb_d[e] = mstrb_d[e] | st_line_strb[p];
          for (int b = 0; b < LINE_BITS / 8; b++) begin
            if (st_line_strb[p][b]) mdata_d[e][8*b +: 8] = st_line_data[p][8*b +: 8];
          end
        end
      end
      if (|en_e) begin
        mdirty_d[e] = 1'b1;
        mupd[e]     = 1'b1;
      end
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
      for (int j = 0; j < NSLOT; j++) if (tgt[j][e] && req_valid[j]) begin
        if (alloc_en[e]) begin
          pf_d[e]      = req_pf[j];
          nofill_d[e]  = req_nofill[j];
          pc_hash_d[e] = req_pc_hash[j];
        end else if (!req_pf[j]) begin
          promo_b[e]  = 1'b1;
        end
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
    hold_valid_b = hold_valid_a && !done_ok;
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
    ax_resp_ready = ax_resp_valid ? (take_h || take_nf) : !hold_valid_a;
  end

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q      <= '0;
      issued_q     <= '0;
      pf_q         <= '0;
      nofill_q     <= '0;
      hold_valid_q <= 1'b0;
    end else begin
      valid_q      <= valid_d;
      issued_q     <= issued_d;
      pf_q         <= pf_d;
      nofill_q     <= nofill_d;
      hold_valid_q <= hold_valid_b;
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
      hold_id_q   <= hold_id_a;
      hold_data_q <= hold_data_a;
    end
  end

endmodule
`default_nettype wire
