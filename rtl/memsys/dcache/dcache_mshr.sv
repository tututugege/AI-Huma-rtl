`default_nettype none
// Ref: MemSubSystem/MSHR.cpp  class MSHR (VIPT Scheme B: 3-Color Probe + Dirty-Evict Snoop + Pure-FF AXI AR)
// Miss status holding registers: 16 entries {valid, issued, line, vcolor, probe_done, syn_wait_wb, discard_spec,
// dirty_evict_seen, merged-store dirty/data/strobe} + 1 AXI R hold slot + 1-cycle S2->S3 pipe_req.
// AXI AR is 100% pure-FF / Phase-A driven (zero combinational path from dcache_s2_fill!).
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
  input  logic [NSLOT-1:0]     find_en,
  input  logic [NSLOT-1:0]     find_pf,
  input  logic [LINE_W-1:0]    find_line   [NSLOT],
  input  logic [1:0]           find_vcolor [NSLOT],
  input  logic [NSLOT-1:0]     req_valid,
  input  logic [NSLOT-1:0]     req_pf,
  input  logic [NSLOT-1:0]     req_nofill,
  input  logic [LINE_W-1:0]    req_line    [NSLOT],
  input  logic [1:0]           req_vcolor  [NSLOT],
  input  logic [11:0]          req_pc_hash [NSLOT],
  // store requests (ports NLD..) merge their word; load requests only allocate
  input  logic [WORD_W-1:0]    req_word    [NST],
  input  logic [DW-1:0]        req_data    [NST],
  input  logic [SBW-1:0]       req_strb    [NST],
  input  st2_t                 req_l2      [NST],
  // fill acknowledge, 3-color probe feedback, dirty-eviction snoop & WB mask
  input  logic                 fill_done,
  input  logic [MSHR_IDW-1:0]  fill_id,
  input  logic                 probe_valid,
  input  logic [MSHR_IDW-1:0]  probe_id,
  input  logic                 probe_done_in,
  input  logic                 probe_syn_dirty,
  input  logic                 dirty_evict_valid,
  input  logic [LINE_W-1:0]    dirty_evict_line,
  input  logic [MSHR_N-1:0]    wb_has_mask,
  // to stage 1/2
  output logic [CNT_W-1:0]     free,
  output logic [NSLOT-1:0]     find_hit,
  output logic                 release_event,
  output logic                 fr_valid,
  output logic                 fr_pf,
  output logic [MSHR_IDW-1:0]  fr_id,
  output logic [LINE_W-1:0]    fr_line,
  output logic [1:0]           fr_vcolor,
  output logic                 fr_dirty,
  output logic [LINE_BITS-1:0] fr_data,
  // VIPT probe metadata (Phase A)
  output logic [MSHR_N-1:0]    mshr_valid_mask,
  output logic [MSHR_N-1:0]    mshr_probe_need_mask,
  output logic [LINE_W-1:0]    mshr_line_addr [MSHR_N],
  output logic [1:0]           mshr_vcolor    [MSHR_N],
  // AXI read master outputs (100% pure-FF / Phase-A driven!)
  output logic                 ax_req_valid,
  output logic [LINE_W-1:0]    ax_req_line,
  output logic [MSHR_IDW-1:0]  ax_req_id,
  output logic [11:0]          ax_req_pc_hash,
  output logic                 ax_resp_ready
);

  // ---------------------------------------------------------------- state
  logic [MSHR_N-1:0]    valid_q, issued_q, mdirty_q, pf_q, nofill_q;
  logic [MSHR_N-1:0]    probe_done_q, syn_wait_wb_q, discard_spec_q, dirty_evict_seen_q;
  logic [1:0]           vcolor_q  [MSHR_N];
  logic [LINE_W-1:0]    line_q    [MSHR_N];
  logic [11:0]          pc_hash_q [MSHR_N];
  logic [LINE_BITS-1:0] mdata_q   [MSHR_N];
  logic [LINE_BITS/8-1:0] mstrb_q [MSHR_N];
  logic                 hold_valid_q;
  logic [MSHR_IDW-1:0]  hold_id_q;
  logic [LINE_BITS-1:0] hold_data_q;
  // S2->S3 miss-only pipeline register
  logic [NSLOT-1:0]     pipe_valid_q, pipe_pf_q, pipe_nofill_q, pipe_dirty_evict_seen_q;
  logic [LINE_W-1:0]    pipe_line_q    [NSLOT];
  logic [1:0]           pipe_vcolor_q  [NSLOT];
  logic [11:0]          pipe_pc_hash_q [NSLOT];
  logic [WORD_W-1:0]    pipe_word_q    [NST];
  logic [DW-1:0]        pipe_data_q    [NST];
  logic [SBW-1:0]       pipe_strb_q    [NST];
  st2_t                 pipe_l2_q      [NST];

  // ---------------------------------------------------------------- A: AXI accept / response (comb_inputs_axi)
  logic [MSHR_N-1:0] issued_a_pre, discard_a_pre, rsel, resp_match;
  logic [MSHR_N-1:0] disc_oh, rel_nf, valid_a, issued_a, discard_a;
  logic [MSHR_N-1:0] syn_wait_a, de_seen_a, probe_done_a_pre;
  logic [1:0]        vcolor_a_pre [MSHR_N];
  logic              take_disc, take_nf, take_h;
  logic              hold_valid_a;
  logic [MSHR_IDW-1:0] hold_id_a;

  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      logic acc_e;
      acc_e            = ax_req_accepted && (ax_req_accepted_id == 8'(e)) && valid_q[e] && !issued_q[e];
      issued_a_pre[e]  = issued_q[e] || acc_e;
      discard_a_pre[e] = discard_spec_q[e] || (acc_e && (syn_wait_wb_q[e] || dirty_evict_seen_q[e]));
      rsel[e]          = (ax_resp_id == 8'(e));
      resp_match[e]    = rsel[e] && valid_q[e] && issued_a_pre[e];
    end
    // Unconditional discard_spec R-drop (even if hold_valid_q == 1, prevents R-channel HoL deadlock)
    take_disc        = ax_resp_valid && |(resp_match & discard_a_pre);
    take_nf          = !take_disc && !hold_valid_q && ax_resp_valid && |(resp_match & ~discard_a_pre & nofill_q);
    take_h           = !take_disc && !hold_valid_q && ax_resp_valid && |(resp_match & ~discard_a_pre & ~nofill_q);
    disc_oh          = take_disc ? (resp_match & discard_a_pre) : '0;
    rel_nf           = take_nf   ? (resp_match & ~discard_a_pre & nofill_q) : '0;
    valid_a          = valid_q & ~rel_nf;
    issued_a         = issued_a_pre & ~disc_oh & ~rel_nf;
    discard_a        = discard_a_pre & ~disc_oh & ~rel_nf;
    syn_wait_a       = syn_wait_wb_q & ~rel_nf;
    de_seen_a        = dirty_evict_seen_q & ~rel_nf;
    probe_done_a_pre = probe_done_q & ~rel_nf;
    for (int e = 0; e < MSHR_N; e++) vcolor_a_pre[e] = rel_nf[e] ? 2'd0 : vcolor_q[e];
    release_event    = take_nf;
    hold_valid_a     = hold_valid_q || take_h;
    hold_id_a        = take_h ? ax_resp_id[MSHR_IDW-1:0] : hold_id_q;
  end

  // ---------------------------------------------------------------- A2: free, find, probe metadata, fill_req
  logic [MSHR_IDW:0]           n_valid;
  logic [$clog2(NSLOT+1)-1:0]  n_pipe;
  logic [CNT_W-1:0]            used_tot;
  ttg_popcount #(.N(MSHR_N)) u_cnt  (.bits(valid_a),      .count(n_valid));
  ttg_popcount #(.N(NSLOT))  u_pcnt (.bits(pipe_valid_q), .count(n_pipe));
  assign used_tot = CNT_W'(n_valid) + CNT_W'(n_pipe);
  assign free     = (used_tot >= CNT_W'(MSHR_N)) ? '0 : (CNT_W'(MSHR_N) - used_tot);

  logic [MSHR_N-1:0] pf_a_base, nofill_a_base, pf_a, nofill_a, probe_done_a;
  logic [1:0]        vcolor_a [MSHR_N];
  logic [NSLOT-1:0]  pipe_pf_a, pipe_nofill_a;
  logic [1:0]        pipe_vcolor_a [NSLOT];
  logic              pipe_match_hold;

  assign pf_a_base     = pf_q & ~rel_nf;
  assign nofill_a_base = nofill_q & ~rel_nf;

  // Parallel MSHR / pipe_req find (replaces 7x16 serial chain; bit-exact equivalent)
  logic [MSHR_N-1:0] find_mshr_m [NSLOT];
  logic [NSLOT-1:0]  find_pipe_raw [NSLOT], find_pipe_oh [NSLOT];
  logic [NSLOT-1:0]  find_hit_mshr, find_hit_pipe;
  for (genvar k = 0; k < NSLOT; k++) begin : g_find_k
    always_comb begin
      for (int e = 0; e < MSHR_N; e++) begin
        find_mshr_m[k][e] = find_en[k] && valid_a[e] && (line_q[e] == find_line[k]);
      end
      find_hit_mshr[k] = |find_mshr_m[k];
      for (int p = 0; p < NSLOT; p++) begin
        find_pipe_raw[k][p] = find_en[k] && !find_hit_mshr[k] && pipe_valid_q[p] && (pipe_line_q[p] == find_line[k]);
      end
    end
    ttg_first_set #(.N(NSLOT)) u_fp_oh (
      .req(find_pipe_raw[k]), .onehot(find_pipe_oh[k]), .any(find_hit_pipe[k])
    );
    assign find_hit[k] = find_hit_mshr[k] || find_hit_pipe[k];
  end

  // Parallel demand-promotion into prefetch MSHR entries (first matching demand slot k supplies vcolor if nofill)
  for (genvar e = 0; e < MSHR_N; e++) begin : g_prom_e
    logic [NSLOT-1:0] dem_m, dem_oh;
    logic             dem_any;
    logic [1:0]       dem_vc;
    always_comb begin
      for (int k = 0; k < NSLOT; k++) dem_m[k] = find_mshr_m[k][e] && !find_pf[k];
    end
    ttg_first_set #(.N(NSLOT)) u_dem_e (.req(dem_m), .onehot(dem_oh), .any(dem_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2)) u_dem_vc (.sel(dem_oh), .data(find_vcolor), .out(dem_vc));
    wire prom_e = pf_a_base[e] && dem_any;
    assign pf_a[e]         = prom_e ? 1'b0 : pf_a_base[e];
    assign nofill_a[e]     = prom_e ? 1'b0 : nofill_a_base[e];
    assign vcolor_a[e]     = (prom_e && nofill_a_base[e]) ? dem_vc : vcolor_a_pre[e];
    assign probe_done_a[e] = (prom_e && nofill_a_base[e]) ? 1'b0   : probe_done_a_pre[e];
  end

  // Parallel demand-promotion into prefetch pipe_req slots
  for (genvar p = 0; p < NSLOT; p++) begin : g_prom_p
    logic [NSLOT-1:0] dem_m, dem_oh;
    logic             dem_any;
    logic [1:0]       dem_vc;
    always_comb begin
      for (int k = 0; k < NSLOT; k++) dem_m[k] = find_pipe_oh[k][p] && !find_pf[k];
    end
    ttg_first_set #(.N(NSLOT)) u_dem_p (.req(dem_m), .onehot(dem_oh), .any(dem_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2)) u_dem_pvc (.sel(dem_oh), .data(find_vcolor), .out(dem_vc));
    wire prom_p = pipe_pf_q[p] && dem_any;
    assign pipe_pf_a[p]     = prom_p ? 1'b0 : pipe_pf_q[p];
    assign pipe_nofill_a[p] = prom_p ? 1'b0 : pipe_nofill_q[p];
    assign pipe_vcolor_a[p] = (prom_p && pipe_nofill_q[p]) ? dem_vc : pipe_vcolor_q[p];
  end

  always_comb begin
    pipe_match_hold = 1'b0;
    for (int p = 0; p < NSLOT; p++) begin
      if (pipe_valid_q[p] && (pipe_line_q[p] == line_q[hold_id_q])) pipe_match_hold = 1'b1;
    end

    mshr_valid_mask = valid_a;
    mshr_line_addr  = line_q;
    mshr_vcolor     = vcolor_a;
    for (int e = 0; e < MSHR_N; e++) begin
      mshr_probe_need_mask[e] = valid_a[e] && !probe_done_a[e] && !syn_wait_a[e] && !nofill_a[e];
    end

    // hold_valid_q only ever holds a ~nofill, non-discarded existing entry, so fr_valid / fr_vcolor
    // read pure FFs directly (0-cycle identical; breaks u_s1 -> find_line -> prom_e -> fr_valid -> u_swb!).
    fr_valid  = hold_valid_q && !pipe_match_hold &&
                probe_done_q[hold_id_q] && !syn_wait_wb_q[hold_id_q] && !discard_spec_q[hold_id_q];
    fr_id     = hold_id_q;
    fr_pf     = pf_a[hold_id_q];
    fr_line   = line_q[hold_id_q];
    fr_vcolor = vcolor_q[hold_id_q];
    fr_dirty  = mdirty_q[hold_id_q];
    fr_data   = hold_data_q;
    for (int b = 0; b < LINE_BITS / 8; b++) begin
      if (mstrb_q[hold_id_q][b]) fr_data[8*b +: 8] = mdata_q[hold_id_q][8*b +: 8];
    end
  end

  // ---------------------------------------------------------------- A3: Pure-FF AXI AR & R-ready (comb_outputs_axi)
  logic [MSHR_N-1:0] send_in, send_dem_oh, send_any_oh, send_oh;
  logic              send_dem_any, send_any;
  assign send_in = valid_a & ~issued_a & ~syn_wait_a & ~discard_a & ~de_seen_a;
  ttg_first_set #(.N(MSHR_N)) u_send_dem (.req(send_in & ~pf_a), .onehot(send_dem_oh), .any(send_dem_any));
  ttg_first_set #(.N(MSHR_N)) u_send_any (.req(send_in),         .onehot(send_any_oh), .any(send_any));
  assign send_oh = send_dem_any ? send_dem_oh : send_any_oh;
  ttg_onehot_mux #(.N(MSHR_N), .W(LINE_W)) u_ax_line (.sel(send_oh), .data(line_q),    .out(ax_req_line));
  ttg_onehot_mux #(.N(MSHR_N), .W(12))     u_ax_pc   (.sel(send_oh), .data(pc_hash_q), .out(ax_req_pc_hash));
  ttg_onehot_to_idx #(.N(MSHR_N), .IDXW(MSHR_IDW)) u_ax_id (.onehot(send_oh), .idx(ax_req_id));
  assign ax_req_valid  = send_any;
  assign ax_resp_ready = ax_resp_valid ? (take_disc || take_nf || take_h) : !hold_valid_q;

  // ---------------------------------------------------------------- B: alloc/merge, release, WB-drain, snoop, probe
  logic [MSHR_N-1:0] exist_oh [NSLOT];
  logic [MSHR_N-1:0] tgt [NSLOT];
  logic [MSHR_N-1:0] alloc_en;
  logic [LINE_W-1:0] alloc_line [MSHR_N];

  always_comb begin
    for (int k = 0; k < NSLOT; k++) begin
      exist_oh[k] = '0;
      for (int e = 0; e < MSHR_N; e++) begin
        if (pipe_valid_q[k] && valid_a[e] && (line_q[e] == pipe_line_q[k])) exist_oh[k][e] = 1'b1;
      end
    end
  end
  dcache_mshr_alloc u_alloc (
    .ent_valid(valid_a), .exist_oh(exist_oh), .req_valid(pipe_valid_q), .req_line(pipe_line_q),
    .tgt(tgt), .alloc_en(alloc_en), .alloc_line(alloc_line)
  );

  // Pre-expand each S3 store port's word(s) to 512b line image & 64b byte mask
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

  logic [MSHR_N-1:0]      mdirty_d, mupd;
  logic [LINE_BITS-1:0]   mdata_d [MSHR_N];
  logic [LINE_BITS/8-1:0] mstrb_d [MSHR_N];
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

  // Parallel dirty-evict 26-bit line comparators from pure FFs (decoupled from u_alloc!)
  logic [MSHR_N-1:0] de_match_ent;
  logic [NSLOT-1:0]  de_match_pipe;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) de_match_ent[e]    = (line_q[e] == dirty_evict_line);
    for (int j = 0; j < NSLOT; j++)  de_match_pipe[j] = (pipe_line_q[j] == dirty_evict_line);
  end

  // Parallel Step-0 alloc/merge metadata per MSHR entry (replaces 7-step serial chain; bit-exact equivalent)
  logic [MSHR_N-1:0] s0_pf, s0_nofill, s0_probe_done, s0_syn_wait, s0_de_seen, de_match_e;
  logic [1:0]        s0_vcolor  [MSHR_N];
  logic [11:0]       s0_pc_hash [MSHR_N];

  for (genvar e = 0; e < MSHR_N; e++) begin : g_s0_e
    logic [NSLOT-1:0] hit_j, first_oh, dem_oh;
    logic             first_any, dem_any;
    logic [1:0]       first_vc, dem_vc;
    logic [11:0]      first_pch;
    logic             first_pf, first_nf, first_de, first_de_now;
    always_comb begin
      for (int j = 0; j < NSLOT; j++) hit_j[j] = tgt[j][e] && pipe_valid_q[j];
    end
    ttg_first_set #(.N(NSLOT)) u_fst (.req(hit_j), .onehot(first_oh), .any(first_any));
    ttg_first_set #(.N(NSLOT)) u_dem (.req(hit_j & ~pipe_pf_a), .onehot(dem_oh), .any(dem_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2))  u_fvc  (.sel(first_oh), .data(pipe_vcolor_a),  .out(first_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(2))  u_dvc  (.sel(dem_oh),   .data(pipe_vcolor_a),  .out(dem_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(12)) u_fpch (.sel(first_oh), .data(pipe_pc_hash_q), .out(first_pch));
    assign first_pf     = |(first_oh & pipe_pf_a);
    assign first_nf     = |(first_oh & pipe_nofill_a);
    assign first_de     = |(first_oh & pipe_dirty_evict_seen_q);
    assign first_de_now = |(first_oh & de_match_pipe);
    assign de_match_e[e] = alloc_en[e] ? first_de_now : de_match_ent[e];

    always_comb begin
      if (alloc_en[e] && first_any) begin
        s0_pc_hash[e]    = first_pch;
        s0_de_seen[e]    = first_de;
        s0_syn_wait[e]   = first_de;
        if (first_pf && dem_any) begin
          s0_pf[e]         = 1'b0;
          s0_nofill[e]     = 1'b0;
          s0_vcolor[e]     = first_nf ? dem_vc : first_vc;
          s0_probe_done[e] = 1'b0;
        end else begin
          s0_pf[e]         = first_pf;
          s0_nofill[e]     = first_nf;
          s0_vcolor[e]     = first_vc;
          s0_probe_done[e] = first_nf && !first_de;
        end
      end else if (alloc_en[e]) begin
        s0_pc_hash[e]    = 12'd0;
        s0_pf[e]         = pf_a[e];
        s0_nofill[e]     = nofill_a[e];
        s0_vcolor[e]     = vcolor_a[e];
        s0_probe_done[e] = probe_done_a[e];
        s0_syn_wait[e]   = syn_wait_a[e];
        s0_de_seen[e]    = de_seen_a[e];
      end else begin
        s0_pc_hash[e]    = pc_hash_q[e];
        s0_syn_wait[e]   = syn_wait_a[e];
        s0_de_seen[e]    = de_seen_a[e];
        if (pf_a[e] && dem_any) begin
          s0_pf[e]         = 1'b0;
          s0_nofill[e]     = 1'b0;
          s0_vcolor[e]     = nofill_a[e] ? dem_vc : vcolor_a[e];
          s0_probe_done[e] = nofill_a[e] ? 1'b0   : probe_done_a[e];
        end else begin
          s0_pf[e]         = pf_a[e];
          s0_nofill[e]     = nofill_a[e];
          s0_vcolor[e]     = vcolor_a[e];
          s0_probe_done[e] = probe_done_a[e];
        end
      end
    end
  end

  // Final next state of all control flags (exact sequential semantics of MSHR::comb_inputs_dcache).
  // Note: issued_d, discard_d, and hold_valid_d/hold_id_d NEVER depend on u_alloc (newly allocated entries
  // always have valid_a==0, issued_a==0, discard_a==0 and cannot occupy hold_id_q).
  logic [MSHR_N-1:0] valid_d, issued_d, pf_d, nofill_d;
  logic [MSHR_N-1:0] probe_done_d, syn_wait_d, discard_d, de_seen_d;
  logic [1:0]        vcolor_d  [MSHR_N];
  logic [11:0]       pc_hash_d [MSHR_N];
  logic              hold_valid_d;
  logic [MSHR_IDW-1:0] hold_id_d;
  logic [NSLOT-1:0]  pipe_de_seen_d;

  always_comb begin
    logic evict_hit_now, syn_hit_now, hold_de_hit, hold_valid_s1, fill_rel;
    logic [MSHR_IDW-1:0] hold_id_s1;
    logic [MSHR_N-1:0]   exist_valid_s1;
    evict_hit_now  = 1'b0;
    syn_hit_now    = 1'b0;
    hold_valid_d   = hold_valid_a;
    hold_id_d      = hold_id_a;
    pipe_de_seen_d = '0;

    // Step 0: Load parallel Step-0 state (issued_d / discard_d decoupled from u_alloc)
    for (int e = 0; e < MSHR_N; e++) begin
      valid_d[e]      = valid_a[e] || alloc_en[e];
      issued_d[e]     = issued_a[e];
      pf_d[e]         = s0_pf[e];
      nofill_d[e]     = s0_nofill[e];
      vcolor_d[e]     = s0_vcolor[e];
      probe_done_d[e] = s0_probe_done[e];
      syn_wait_d[e]   = s0_syn_wait[e];
      discard_d[e]    = discard_a[e];
      de_seen_d[e]    = s0_de_seen[e];
      pc_hash_d[e]    = s0_pc_hash[e];
    end

    // Step 1: fill_done release (purely on existing valid_a & issued_a -> zero u_alloc dependency)
    fill_rel = fill_done && hold_valid_q && (hold_id_q == fill_id) && valid_a[fill_id] && issued_a[fill_id];
    exist_valid_s1 = valid_a;
    if (fill_rel) begin
      exist_valid_s1[fill_id] = 1'b0;
      valid_d[fill_id]        = 1'b0;
      issued_d[fill_id]       = 1'b0;
      pf_d[fill_id]           = 1'b0;
      nofill_d[fill_id]       = 1'b0;
      vcolor_d[fill_id]       = 2'd0;
      probe_done_d[fill_id]   = 1'b0;
      syn_wait_d[fill_id]     = 1'b0;
      discard_d[fill_id]      = 1'b0;
      de_seen_d[fill_id]      = 1'b0;
      if (hold_valid_d && (hold_id_d == fill_id)) begin
        hold_valid_d = 1'b0;
        hold_id_d    = '0;
      end
    end
    hold_valid_s1 = hold_valid_d;
    hold_id_s1    = hold_id_d;

    // Step 2: Release previously waiting syn_wait_wb entries once WB drained & stale R discarded
    for (int e = 0; e < MSHR_N; e++) begin
      evict_hit_now = dirty_evict_valid && de_match_e[e];
      syn_hit_now   = probe_valid && probe_syn_dirty && (probe_id == MSHR_IDW'(e));
      if (valid_d[e] && syn_wait_d[e] && !discard_d[e] && !issued_d[e] &&
          !evict_hit_now && !syn_hit_now && !wb_has_mask[e]) begin
        syn_wait_d[e]   = 1'b0;
        de_seen_d[e]    = 1'b0;
        probe_done_d[e] = 1'b1;
      end
    end

    // Step 3: Snoop ANY dirty eviction (normal fill victim OR dirty synonym) against all MSHRs & incoming pipe_req
    hold_de_hit = dirty_evict_valid && hold_valid_s1 && exist_valid_s1[hold_id_s1] && de_match_ent[hold_id_s1];
    if (hold_de_hit) begin
      hold_valid_d = 1'b0;
      hold_id_d    = '0;
    end
    if (dirty_evict_valid) begin
      for (int e = 0; e < MSHR_N; e++) begin
        if (valid_d[e] && de_match_e[e]) begin
          de_seen_d[e]    = 1'b1;
          syn_wait_d[e]   = 1'b1;
          probe_done_d[e] = 1'b0;
        end
        // Existing-entry issued/discard update uses pure-FF de_match_ent (zero dependency on u_alloc!)
        if (exist_valid_s1[e] && de_match_ent[e]) begin
          if (hold_valid_s1 && (hold_id_s1 == MSHR_IDW'(e))) begin
            issued_d[e]  = 1'b0;
            discard_d[e] = 1'b0;
          end else if (issued_d[e]) begin
            discard_d[e] = 1'b1;
          end
        end
      end
      for (int p = 0; p < NSLOT; p++) begin
        if (req_valid[p] && (req_line[p] == dirty_evict_line)) begin
          pipe_de_seen_d[p] = 1'b1;
        end
      end
    end

    // Step 4: Apply 3-Color Tag Probe feedback from dcache_s2_fill (probe_id always references exist_valid_s1)
    if (probe_valid && exist_valid_s1[probe_id]) begin
      if (probe_syn_dirty) begin
        syn_wait_d[probe_id]   = 1'b1;
        probe_done_d[probe_id] = 1'b0;
        if (hold_valid_d && (hold_id_d == probe_id)) begin
          hold_valid_d        = 1'b0;
          hold_id_d           = '0;
          issued_d[probe_id]  = 1'b0;
          discard_d[probe_id] = 1'b0;
        end else if (issued_d[probe_id]) begin
          discard_d[probe_id] = 1'b1;
        end
      end else if (probe_done_in) begin
        if (!syn_wait_d[probe_id] && !de_seen_d[probe_id] && !discard_d[probe_id]) begin
          probe_done_d[probe_id] = 1'b1;
        end
      end
    end
  end

  // ---------------------------------------------------------------- registers
  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q                 <= '0;
      issued_q                <= '0;
      pf_q                    <= '0;
      nofill_q                <= '0;
      probe_done_q            <= '0;
      syn_wait_wb_q           <= '0;
      discard_spec_q          <= '0;
      dirty_evict_seen_q      <= '0;
      hold_valid_q            <= 1'b0;
      hold_id_q               <= '0;
      pipe_valid_q            <= '0;
      pipe_pf_q               <= '0;
      pipe_nofill_q           <= '0;
      pipe_dirty_evict_seen_q <= '0;
      for (int e = 0; e < MSHR_N; e++) vcolor_q[e] <= 2'd0;
    end else begin
      valid_q                 <= valid_d;
      issued_q                <= issued_d;
      pf_q                    <= pf_d;
      nofill_q                <= nofill_d;
      probe_done_q            <= probe_done_d;
      syn_wait_wb_q           <= syn_wait_d;
      discard_spec_q          <= discard_d;
      dirty_evict_seen_q      <= de_seen_d;
      hold_valid_q            <= hold_valid_d;
      hold_id_q               <= hold_id_d;
      for (int e = 0; e < MSHR_N; e++) vcolor_q[e] <= vcolor_d[e];
      pipe_valid_q            <= req_valid;
      pipe_dirty_evict_seen_q <= pipe_de_seen_d;
      for (int k = 0; k < NSLOT; k++) if (req_valid[k]) begin
        pipe_pf_q[k]     <= req_pf[k];
        pipe_nofill_q[k] <= req_nofill[k];
      end
    end
  end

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
      hold_data_q <= ax_resp_data;
    end
    for (int k = 0; k < NSLOT; k++) if (req_valid[k]) begin
      pipe_line_q[k]    <= req_line[k];
      pipe_vcolor_q[k]  <= req_vcolor[k];
      pipe_pc_hash_q[k] <= req_pc_hash[k];
    end
    for (int p = 0; p < NST; p++) if (req_valid[NLD+p]) begin
      pipe_word_q[p] <= req_word[p];
      pipe_data_q[p] <= req_data[p];
      pipe_strb_q[p] <= req_strb[p];
      pipe_l2_q[p]   <= req_l2[p];
    end
  end

`ifndef SYNTHESIS
  // Structural invariant guaranteeing pure-FF fr_valid / fr_vcolor equivalence
  assert property (@(posedge clk) disable iff (!rst_n)
    hold_valid_q |-> (valid_q[hold_id_q] && issued_q[hold_id_q] && !nofill_q[hold_id_q] &&
                      !discard_spec_q[hold_id_q] && !rel_nf[hold_id_q]));
`endif

endmodule
`default_nettype wire
