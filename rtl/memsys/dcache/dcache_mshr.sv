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
  input  logic [UTAG_W-1:0]    find_utag   [NSLOT],
  input  logic [NSLOT-1:0]     find_utag_v,
  input  logic [NSLOT-1:0]     req_valid,
  input  logic [NSLOT-1:0]     req_pf,
  input  logic [NSLOT-1:0]     req_nofill,
  input  logic [LINE_W-1:0]    req_line    [NSLOT],
  input  logic [1:0]           req_vcolor  [NSLOT],
  input  logic [UTAG_W-1:0]    req_utag    [NSLOT],
  input  logic [NSLOT-1:0]     req_utag_v,
  input  logic [11:0]          req_pc_hash [NSLOT],
  // store requests (ports NLD..) merge their 64B line; load requests only allocate
  input  logic [LINE_BITS-1:0]  req_data    [NST],
  input  logic [LINE_BYTES-1:0] req_strb    [NST],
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
  // Cycle-2 pure-FF P3 ICache/PTW coherent probe presence check (lookup-only, never promotes)
  input  logic                     p3_find_en,
  input  logic [LINE_W-1:0]        p3_find_line,
  // to stage 1/2/3
  output logic [CNT_W-1:0]         free,
  output logic [ST_POOL_CNT_W-1:0] st_pool_free,
  output logic [NSLOT-1:0]         find_hit,
  output logic [NST-1:0]           find_st_dirty,
  output logic                     p3_find_hit,
  output logic                     release_event,
  output logic                 fr_valid,
  output logic                 fr_pf,
  output logic [MSHR_IDW-1:0]  fr_id,
  output logic [LINE_W-1:0]    fr_line,
  output logic [1:0]           fr_vcolor,
  output logic [UTAG_W-1:0]    fr_utag,
  output logic                 fr_utag_v,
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
  logic [MSHR_N-1:0]        valid_q, issued_q, mdirty_q, pf_q, nofill_q;
  logic [MSHR_N-1:0]        probe_done_q, syn_wait_wb_q, discard_spec_q, dirty_evict_seen_q;
  logic [1:0]               vcolor_q  [MSHR_N];
  logic [UTAG_W-1:0]        utag_q    [MSHR_N];
  logic [MSHR_N-1:0]        utag_v_q;
  logic [LINE_W-1:0]        line_q    [MSHR_N];
  logic [11:0]              pc_hash_q [MSHR_N];
  // A7: dynamic K=ST_POOL_N (8) store-merge 512b+64b data pool shared across MSHRs
  logic [ST_POOL_N-1:0]     st_pool_valid_q;
  logic [ST_POOL_CNT_W-1:0] n_st_pool_q;
  logic [ST_POOL_W-1:0]     mst_id_q       [MSHR_N];
  logic [LINE_BITS-1:0]     st_pool_data_q [ST_POOL_N];
  logic [LINE_BYTES-1:0]    st_pool_strb_q [ST_POOL_N];
  logic                     hold_valid_q;
  logic [MSHR_IDW-1:0]      hold_id_q;
  logic [LINE_BITS-1:0]     hold_data_q;
  logic [MSHR_IDW:0]        n_valid_q;
  // S2->S3 miss-only pipeline register
  logic [NSLOT-1:0]     pipe_valid_q, pipe_pf_q, pipe_nofill_q, pipe_dirty_evict_seen_q;
  logic [LINE_W-1:0]    pipe_line_q    [NSLOT];
  logic [1:0]           pipe_vcolor_q  [NSLOT];
  logic [UTAG_W-1:0]    pipe_utag_q    [NSLOT];
  logic [NSLOT-1:0]     pipe_utag_v_q;
  logic [11:0]          pipe_pc_hash_q [NSLOT];
  logic [LINE_BITS-1:0]  pipe_data_q    [NST];
  logic [LINE_BYTES-1:0] pipe_strb_q    [NST];

  // ---------------------------------------------------------------- A: AXI accept / response (comb_inputs_axi)
  // L2 read hit latency >= 4 cycles, so an R-beat never returns on the exact cycle AR is accepted.
  // Removing acc_e from R-response matching (SVA-guarded) severs l2/rd_acc_id_q -> dcache_mshr -> s2_ld/l2!
  logic [MSHR_N-1:0]   issued_a_pre, discard_a_pre, rsel;
  logic [MSHR_N-1:0]   disc_cand, nf_cand, h_cand;
  logic [MSHR_N-1:0]   disc_oh, rel_nf, valid_a, issued_a, discard_a;
  logic [MSHR_N-1:0]   syn_wait_a, de_seen_a, probe_done_a_pre, utag_v_a_pre;
  logic [1:0]          vcolor_a_pre [MSHR_N];
  logic [UTAG_W-1:0]   utag_a_pre   [MSHR_N];
  logic                id_in_range, take_disc, take_nf, take_h;
  logic                hold_valid_a;
  logic [MSHR_IDW-1:0] resp_idx, hold_id_a;

  assign id_in_range = (ax_resp_id[7:MSHR_IDW] == '0);
  assign resp_idx    = ax_resp_id[MSHR_IDW-1:0];
  assign disc_cand   = valid_q & issued_q & discard_spec_q;
  assign nf_cand     = valid_q & issued_q & ~discard_spec_q & nofill_q;
  assign h_cand      = valid_q & issued_q & ~discard_spec_q & ~nofill_q;

  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      logic acc_e;
      acc_e            = ax_req_accepted && (ax_req_accepted_id == 8'(e)) && valid_q[e] && !issued_q[e];
      issued_a_pre[e]  = issued_q[e] || acc_e;
      discard_a_pre[e] = discard_spec_q[e] || (acc_e && (syn_wait_wb_q[e] || dirty_evict_seen_q[e]));
      rsel[e]          = id_in_range && (resp_idx == MSHR_IDW'(e));
    end
    // Unconditional discard_spec R-drop (even if hold_valid_q == 1, prevents R-channel HoL deadlock)
    take_disc        = ax_resp_valid && id_in_range && disc_cand[resp_idx];
    take_nf          = !hold_valid_q && ax_resp_valid && id_in_range && nf_cand[resp_idx];
    take_h           = !hold_valid_q && ax_resp_valid && id_in_range && h_cand[resp_idx];
    disc_oh          = take_disc ? rsel : '0;
    rel_nf           = take_nf   ? rsel : '0;
    valid_a          = valid_q & ~rel_nf;
    issued_a         = issued_a_pre & ~disc_oh & ~rel_nf;
    discard_a        = discard_a_pre & ~disc_oh & ~rel_nf;
    syn_wait_a       = syn_wait_wb_q & ~rel_nf;
    de_seen_a        = dirty_evict_seen_q & ~rel_nf;
    probe_done_a_pre = probe_done_q & ~rel_nf;
    utag_v_a_pre     = utag_v_q & ~rel_nf;
    for (int e = 0; e < MSHR_N; e++) begin
      vcolor_a_pre[e] = rel_nf[e] ? 2'd0 : vcolor_q[e];
      utag_a_pre[e]   = rel_nf[e] ? '0   : utag_q[e];
    end
    release_event    = take_nf;
    hold_valid_a     = hold_valid_q || take_h;
    hold_id_a        = take_h ? resp_idx : hold_id_q;
  end

  // ---------------------------------------------------------------- A2: free, find, probe metadata, fill_req
  // Decouple free from rel_nf: pre-registered n_valid_q + pure-FF n_pipe -> final 2:1 mux on take_nf.
  logic [$clog2(NSLOT+1)-1:0]  n_pipe;
  logic [CNT_W-1:0]            used_q_tot, used_nf_tot, free_no_nf, free_with_nf;
  ttg_popcount #(.N(NSLOT)) u_pcnt (.bits(pipe_valid_q), .count(n_pipe));
  assign used_q_tot   = CNT_W'(n_valid_q) + CNT_W'(n_pipe);
  assign used_nf_tot  = used_q_tot - CNT_W'(1);
  assign free_no_nf   = (used_q_tot  >= CNT_W'(MSHR_N)) ? '0 : (CNT_W'(MSHR_N) - used_q_tot);
  assign free_with_nf = (used_nf_tot >= CNT_W'(MSHR_N)) ? '0 : (CNT_W'(MSHR_N) - used_nf_tot);
  assign free         = take_nf ? free_with_nf : free_no_nf;

  // A7: pure-FF store-merge pool free count (conservatively deducts in-flight pipe store slot)
  logic [$clog2(NST+1)-1:0] n_pipe_st;
  logic [ST_POOL_CNT_W-1:0] st_used_tot;
  ttg_popcount #(.N(NST)) u_st_pipe_pcnt (.bits(pipe_valid_q[NSLOT-1:NLD]), .count(n_pipe_st));
  assign st_used_tot  = n_st_pool_q + ST_POOL_CNT_W'(n_pipe_st);
  assign st_pool_free = (st_used_tot >= ST_POOL_CNT_W'(ST_POOL_N))
                        ? '0 : (ST_POOL_CNT_W'(ST_POOL_N) - st_used_tot);

  logic [MSHR_N-1:0] pf_a_base, nofill_a_base, pf_a, nofill_a, probe_done_a, utag_v_a;
  logic [1:0]        vcolor_a [MSHR_N];
  logic [UTAG_W-1:0] utag_a   [MSHR_N];
  logic [NSLOT-1:0]  pipe_pf_a, pipe_nofill_a, pipe_utag_v_a;
  logic [1:0]        pipe_vcolor_a [NSLOT];
  logic [UTAG_W-1:0] pipe_utag_a   [NSLOT];
  logic              pipe_match_hold;

  assign pf_a_base     = pf_q & ~rel_nf;
  assign nofill_a_base = nofill_q & ~rel_nf;

  // Parallel MSHR / pipe_req find (replaces 7x16 serial chain; bit-exact equivalent)
  logic [MSHR_N-1:0] find_line_eq [NSLOT];
  logic [MSHR_N-1:0] find_mshr_m [NSLOT];
  logic [NSLOT-1:0]  find_pipe_raw [NSLOT], find_pipe_oh [NSLOT];
  logic [NSLOT-1:0]  find_hit_mshr, find_hit_pipe;
  for (genvar k = 0; k < NSLOT; k++) begin : g_find_k
    always_comb begin
      for (int e = 0; e < MSHR_N; e++) begin
        find_line_eq[k][e] = (line_q[e] == find_line[k]);
        find_mshr_m[k][e]  = find_en[k] && valid_a[e] && find_line_eq[k][e];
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

  // A7: whether a store port's MSHR/pipe_req hit already owns a store-merge pool slot
  for (genvar i = 0; i < NST; i++) begin : g_find_st_dirty
    assign find_st_dirty[i] = find_hit_mshr[NLD+i]
        ? (|(find_mshr_m[NLD+i] & mdirty_q))
        : (find_hit_pipe[NLD+i] && (|find_pipe_oh[NLD+i][NSLOT-1:NLD]));
  end

  // Cycle-2 pure-FF P3 ICache/PTW coherent probe presence check (lookup-only, never promotes)
  always_comb begin
    logic p3_mshr_hit, p3_pipe_hit;
    p3_mshr_hit = 1'b0;
    p3_pipe_hit = 1'b0;
    for (int e = 0; e < MSHR_N; e++) begin
      if (valid_a[e] && (line_q[e] == p3_find_line)) p3_mshr_hit = 1'b1;
    end
    for (int p = 0; p < NSLOT; p++) begin
      if (pipe_valid_q[p] && (pipe_line_q[p] == p3_find_line)) p3_pipe_hit = 1'b1;
    end
    p3_find_hit = p3_find_en && (p3_mshr_hit || p3_pipe_hit);
  end

  // Parallel demand-promotion into prefetch MSHR entries + utag fill when !utag_valid
  for (genvar e = 0; e < MSHR_N; e++) begin : g_prom_e
    logic [NSLOT-1:0] dem_m, dem_oh, dem_ut_m, dem_ut_oh;
    logic             dem_any, dem_ut_any;
    logic [1:0]       dem_vc;
    logic [UTAG_W-1:0] dem_ut;
    always_comb begin
      for (int k = 0; k < NSLOT; k++) begin
        dem_m[k]    = find_mshr_m[k][e] && !find_pf[k];
        dem_ut_m[k] = find_mshr_m[k][e] && !find_pf[k] && find_utag_v[k];
      end
    end
    ttg_first_set #(.N(NSLOT)) u_dem_e    (.req(dem_m),    .onehot(dem_oh),    .any(dem_any));
    ttg_first_set #(.N(NSLOT)) u_dem_ut_e (.req(dem_ut_m), .onehot(dem_ut_oh), .any(dem_ut_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2))      u_dem_vc (.sel(dem_oh),    .data(find_vcolor), .out(dem_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(UTAG_W)) u_dem_ut (.sel(dem_ut_oh), .data(find_utag),   .out(dem_ut));
    wire prom_e   = pf_a_base[e] && dem_any;
    wire fill_ut  = !utag_v_a_pre[e] && dem_ut_any;
    assign pf_a[e]         = prom_e ? 1'b0 : pf_a_base[e];
    assign nofill_a[e]     = prom_e ? 1'b0 : nofill_a_base[e];
    assign vcolor_a[e]     = (prom_e && nofill_a_base[e]) ? dem_vc : vcolor_a_pre[e];
    assign probe_done_a[e] = (prom_e && nofill_a_base[e]) ? 1'b0   : probe_done_a_pre[e];
    assign utag_v_a[e]     = fill_ut ? 1'b1   : utag_v_a_pre[e];
    assign utag_a[e]       = fill_ut ? dem_ut : utag_a_pre[e];
  end

  // Parallel demand-promotion into prefetch pipe_req slots + utag fill when !pipe_utag_v_q
  for (genvar p = 0; p < NSLOT; p++) begin : g_prom_p
    logic [NSLOT-1:0] dem_m, dem_oh, dem_ut_m, dem_ut_oh;
    logic             dem_any, dem_ut_any;
    logic [1:0]       dem_vc;
    logic [UTAG_W-1:0] dem_ut;
    always_comb begin
      for (int k = 0; k < NSLOT; k++) begin
        dem_m[k]    = find_pipe_oh[k][p] && !find_pf[k];
        dem_ut_m[k] = find_pipe_oh[k][p] && !find_pf[k] && find_utag_v[k];
      end
    end
    ttg_first_set #(.N(NSLOT)) u_dem_p    (.req(dem_m),    .onehot(dem_oh),    .any(dem_any));
    ttg_first_set #(.N(NSLOT)) u_dem_ut_p (.req(dem_ut_m), .onehot(dem_ut_oh), .any(dem_ut_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2))      u_dem_pvc (.sel(dem_oh),    .data(find_vcolor), .out(dem_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(UTAG_W)) u_dem_put (.sel(dem_ut_oh), .data(find_utag),   .out(dem_ut));
    wire prom_p  = pipe_pf_q[p] && dem_any;
    wire fill_ut = !pipe_utag_v_q[p] && dem_ut_any;
    assign pipe_pf_a[p]     = prom_p ? 1'b0 : pipe_pf_q[p];
    assign pipe_nofill_a[p] = prom_p ? 1'b0 : pipe_nofill_q[p];
    assign pipe_vcolor_a[p] = (prom_p && pipe_nofill_q[p]) ? dem_vc : pipe_vcolor_q[p];
    assign pipe_utag_v_a[p] = fill_ut ? 1'b1   : pipe_utag_v_q[p];
    assign pipe_utag_a[p]   = fill_ut ? dem_ut : pipe_utag_q[p];
  end

  logic [ST_POOL_W-1:0]  fr_st_id;
  logic [LINE_BITS-1:0]  fr_st_data;
  logic [LINE_BYTES-1:0] fr_st_strb;
  assign fr_st_id   = mst_id_q[hold_id_q];
  assign fr_st_data = st_pool_data_q[fr_st_id];
  assign fr_st_strb = st_pool_strb_q[fr_st_id];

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
    fr_utag   = utag_a[hold_id_q];
    fr_utag_v = utag_v_a[hold_id_q];
    fr_dirty  = mdirty_q[hold_id_q];
    fr_data   = hold_data_q;
    if (mdirty_q[hold_id_q]) begin
      for (int b = 0; b < LINE_BYTES; b++) begin
        if (fr_st_strb[b]) fr_data[8*b +: 8] = fr_st_data[8*b +: 8];
      end
    end
  end

  // ---------------------------------------------------------------- A3: Decoupled AXI AR & R-ready (Wave 9 T7)
  // Sever l2_cache/dc_r_q -> ax_resp_* -> send_in -> ax_req_* boomerang AND decouple ax_req_accepted
  // from 16b priority encoders & 16:1 muxes via parallel top-2 (best1, best2) pre-selection.
  // Invariants (SVA): rel_nf[e] |-> issued_q[e]; discard_spec_q[e] |-> (syn_wait_wb_q[e] | dirty_evict_seen_q[e]).
  logic [MSHR_N-1:0]   send_base, dem_prom_raw, send_dem_mask, send_pf_mask;
  logic [MSHR_N-1:0]   dem1_oh, dem2_oh, pf1_oh, pf2_oh, best1_oh, best2_oh;
  logic                dem1_v, dem2_v, pf1_v, pf2_v, best1_v, best2_v;
  logic [LINE_W-1:0]   best1_line, best2_line;
  logic [11:0]         best1_pc, best2_pc;
  logic [MSHR_IDW-1:0] best1_id, best2_id;
  logic                acc_hits_best1;

  assign send_base = valid_q & ~issued_q & ~syn_wait_wb_q & ~discard_spec_q & ~dirty_evict_seen_q;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      logic hit_d;
      hit_d = 1'b0;
      for (int k = 0; k < NSLOT; k++) begin
        if (find_en[k] && !find_pf[k] && find_line_eq[k][e]) hit_d = 1'b1;
      end
      dem_prom_raw[e] = pf_q[e] && hit_d;
    end
  end
  assign send_dem_mask = send_base & (~pf_q | dem_prom_raw);
  assign send_pf_mask  = send_base & ( pf_q & ~dem_prom_raw);

  // Parallel 4x4-bit nibble top-2 encoder (replaces 2x serial 16b ttg_first_set ripple on send_dem/send_pf)
  function automatic void top2_16(
    input  logic [15:0] m,
    output logic [15:0] oh1,
    output logic        v1,
    output logic [15:0] oh2,
    output logic        v2
  );
    logic [3:0] nv1, nv2;
    logic [3:0] noh1 [4], noh2 [4];
    for (int g = 0; g < 4; g++) begin
      logic [3:0] b;
      b = m[4 * g +: 4];
      nv1[g]     = |b;
      noh1[g][0] = b[0];
      noh1[g][1] = b[1] && !b[0];
      noh1[g][2] = b[2] && !b[0] && !b[1];
      noh1[g][3] = b[3] && !b[0] && !b[1] && !b[2];
      noh2[g][0] = 1'b0;
      noh2[g][1] = b[1] && b[0];
      noh2[g][2] = b[2] && (b[0] ^ b[1]);
      noh2[g][3] = b[3] && ((b[0] && !b[1] && !b[2]) || (!b[0] && b[1] && !b[2]) || (!b[0] && !b[1] && b[2]));
      nv2[g]     = |noh2[g];
    end
    v1  = |nv1;
    oh1 = nv1[0] ? {12'd0, noh1[0]}
        : nv1[1] ? {8'd0, noh1[1], 4'd0}
        : nv1[2] ? {4'd0, noh1[2], 8'd0}
                 : {noh1[3], 12'd0};
    if (nv2[0]) begin
      v2  = 1'b1;
      oh2 = {12'd0, noh2[0]};
    end else if (nv1[0]) begin
      v2  = |nv1[3:1];
      oh2 = nv1[1] ? {8'd0, noh1[1], 4'd0}
          : nv1[2] ? {4'd0, noh1[2], 8'd0}
                   : {noh1[3], 12'd0};
    end else if (nv2[1]) begin
      v2  = 1'b1;
      oh2 = {8'd0, noh2[1], 4'd0};
    end else if (nv1[1]) begin
      v2  = |nv1[3:2];
      oh2 = nv1[2] ? {4'd0, noh1[2], 8'd0} : {noh1[3], 12'd0};
    end else if (nv2[2]) begin
      v2  = 1'b1;
      oh2 = {4'd0, noh2[2], 8'd0};
    end else if (nv1[2]) begin
      v2  = nv1[3];
      oh2 = {noh1[3], 12'd0};
    end else begin
      v2  = nv2[3];
      oh2 = {noh2[3], 12'd0};
    end
  endfunction

  if (MSHR_N == 16) begin : g_top2_16
    always_comb begin
      top2_16(send_dem_mask, dem1_oh, dem1_v, dem2_oh, dem2_v);
      top2_16(send_pf_mask,  pf1_oh,  pf1_v,  pf2_oh,  pf2_v);
    end
  end else begin : g_top2_gen
    ttg_first_set #(.N(MSHR_N)) u_send_dem1 (.req(send_dem_mask),            .onehot(dem1_oh), .any(dem1_v));
    ttg_first_set #(.N(MSHR_N)) u_send_dem2 (.req(send_dem_mask & ~dem1_oh), .onehot(dem2_oh), .any(dem2_v));
    ttg_first_set #(.N(MSHR_N)) u_send_pf1  (.req(send_pf_mask),             .onehot(pf1_oh),  .any(pf1_v));
    ttg_first_set #(.N(MSHR_N)) u_send_pf2  (.req(send_pf_mask & ~pf1_oh),   .onehot(pf2_oh),  .any(pf2_v));
  end

  assign best1_v  = dem1_v || pf1_v;
  assign best1_oh = dem1_v ? dem1_oh : pf1_oh;
  assign best2_v  = dem2_v || (dem1_v ? pf1_v : pf2_v);
  assign best2_oh = dem2_v ? dem2_oh : (dem1_v ? pf1_oh : pf2_oh);

  ttg_onehot_mux #(.N(MSHR_N), .W(LINE_W)) u_ax_line1 (.sel(best1_oh), .data(line_q),    .out(best1_line));
  ttg_onehot_mux #(.N(MSHR_N), .W(12))     u_ax_pc1   (.sel(best1_oh), .data(pc_hash_q), .out(best1_pc));
  ttg_onehot_to_idx #(.N(MSHR_N), .IDXW(MSHR_IDW)) u_ax_id1 (.onehot(best1_oh), .idx(best1_id));

  ttg_onehot_mux #(.N(MSHR_N), .W(LINE_W)) u_ax_line2 (.sel(best2_oh), .data(line_q),    .out(best2_line));
  ttg_onehot_mux #(.N(MSHR_N), .W(12))     u_ax_pc2   (.sel(best2_oh), .data(pc_hash_q), .out(best2_pc));
  ttg_onehot_to_idx #(.N(MSHR_N), .IDXW(MSHR_IDW)) u_ax_id2 (.onehot(best2_oh), .idx(best2_id));

  assign acc_hits_best1 = ax_req_accepted && best1_v &&
                          (ax_req_accepted_id[7:MSHR_IDW] == '0) &&
                          (ax_req_accepted_id[MSHR_IDW-1:0] == best1_id);
  assign ax_req_valid   = acc_hits_best1 ? best2_v    : best1_v;
  assign ax_req_line    = acc_hits_best1 ? best2_line : best1_line;
  assign ax_req_pc_hash = acc_hits_best1 ? best2_pc   : best1_pc;
  assign ax_req_id      = acc_hits_best1 ? best2_id   : best1_id;
  assign ax_resp_ready  = ax_resp_valid
      ? (id_in_range && valid_q[resp_idx] && issued_q[resp_idx] && (discard_spec_q[resp_idx] || !hold_valid_q))
      : !hold_valid_q;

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

  // Fill release (purely on existing valid_a & issued_a -> zero u_alloc dependency)
  wire fill_rel = fill_done && hold_valid_q && (hold_id_q == fill_id) && valid_a[fill_id] && issued_a[fill_id];

  // A7: Dynamic K=ST_POOL_N (8) store-merge pool allocator, 64B byte merger & fill_rel reclamation (NST == 1)
  logic [MSHR_N-1:0]        st_tgt_oh;
  logic                     st_tgt_any, st_tgt_existing_dirty, st_tgt_need_alloc;
  logic [ST_POOL_W-1:0]     st_tgt_existing_id, st_pool_alloc_id, st_wr_id;
  logic [ST_POOL_N-1:0]     st_pool_alloc_oh, st_pool_alloc_set, st_pool_rel_clr, st_pool_valid_d, st_pool_wr_oh;
  logic                     st_pool_alloc_avail;
  logic [ST_POOL_CNT_W-1:0] n_st_pool_d;
  logic [LINE_BITS-1:0]     st_pool_data_d [ST_POOL_N];
  logic [LINE_BYTES-1:0]    st_pool_strb_d [ST_POOL_N];
  logic [MSHR_N-1:0]        mdirty_d;

  assign st_tgt_oh             = tgt[NLD];
  assign st_tgt_any            = |st_tgt_oh;
  assign st_tgt_existing_dirty = |(st_tgt_oh & ~alloc_en & mdirty_q);
  assign st_tgt_need_alloc     = st_tgt_any && !st_tgt_existing_dirty;

  ttg_onehot_mux #(.N(MSHR_N), .W(ST_POOL_W)) u_st_exist_id (
    .sel(st_tgt_oh), .data(mst_id_q), .out(st_tgt_existing_id)
  );
  ttg_first_set #(.N(ST_POOL_N)) u_st_pool_alloc (
    .req(~st_pool_valid_q), .onehot(st_pool_alloc_oh), .any(st_pool_alloc_avail)
  );
  ttg_onehot_to_idx #(.N(ST_POOL_N), .IDXW(ST_POOL_W)) u_st_pool_idx (
    .onehot(st_pool_alloc_oh), .idx(st_pool_alloc_id)
  );

  assign st_wr_id = st_tgt_existing_dirty ? st_tgt_existing_id : st_pool_alloc_id;
  always_comb begin
    for (int s = 0; s < ST_POOL_N; s++) begin
      st_pool_wr_oh[s] = st_tgt_any && (st_wr_id == ST_POOL_W'(s));
      if (st_tgt_need_alloc) begin
        st_pool_strb_d[s] = pipe_strb_q[0];
        st_pool_data_d[s] = pipe_data_q[0];
      end else begin
        st_pool_strb_d[s] = st_pool_strb_q[s] | pipe_strb_q[0];
        st_pool_data_d[s] = st_pool_data_q[s];
        for (int b = 0; b < LINE_BYTES; b++) begin
          if (pipe_strb_q[0][b]) st_pool_data_d[s][8*b +: 8] = pipe_data_q[0][8*b +: 8];
        end
      end
    end
  end

  assign st_pool_alloc_set = st_tgt_need_alloc ? st_pool_alloc_oh : '0;
  assign st_pool_rel_clr   = (fill_rel && mdirty_q[fill_id]) ? (ST_POOL_N'(1) << mst_id_q[fill_id]) : '0;
  assign st_pool_valid_d   = (st_pool_valid_q & ~st_pool_rel_clr) | st_pool_alloc_set;
  ttg_popcount #(.N(ST_POOL_N)) u_st_pcnt_d (.bits(st_pool_valid_d), .count(n_st_pool_d));

  always_comb begin
    for (int e = 0; e < MSHR_N; e++) begin
      if (fill_rel && (fill_id == MSHR_IDW'(e))) mdirty_d[e] = 1'b0;
      else if (st_tgt_oh[e])                     mdirty_d[e] = 1'b1;
      else if (alloc_en[e])                      mdirty_d[e] = 1'b0;
      else                                       mdirty_d[e] = mdirty_q[e];
    end
  end

  logic unused_st_pool_ok;
  assign unused_st_pool_ok = &{1'b0, st_pool_alloc_avail};

  // Parallel dirty-evict 26-bit line comparators from pure FFs (decoupled from u_alloc!)
  logic [MSHR_N-1:0] de_match_ent;
  logic [NSLOT-1:0]  de_match_pipe;
  always_comb begin
    for (int e = 0; e < MSHR_N; e++) de_match_ent[e]    = (line_q[e] == dirty_evict_line);
    for (int j = 0; j < NSLOT; j++)  de_match_pipe[j] = (pipe_line_q[j] == dirty_evict_line);
  end

  // Parallel Step-0 alloc/merge metadata per MSHR entry (replaces 7-step serial chain; bit-exact equivalent)
  logic [MSHR_N-1:0] s0_pf, s0_nofill, s0_probe_done, s0_syn_wait, s0_de_seen, de_match_e, s0_utag_v;
  logic [1:0]        s0_vcolor  [MSHR_N];
  logic [UTAG_W-1:0] s0_utag    [MSHR_N];
  logic [11:0]       s0_pc_hash [MSHR_N];

  for (genvar e = 0; e < MSHR_N; e++) begin : g_s0_e
    logic [NSLOT-1:0] hit_j, first_oh, dem_oh, ut_oh;
    logic             first_any, dem_any, ut_any;
    logic [1:0]       first_vc, dem_vc;
    logic [UTAG_W-1:0] first_ut, any_ut;
    logic [11:0]      first_pch;
    logic             first_pf, first_nf, first_de, first_de_now, first_utv;
    always_comb begin
      for (int j = 0; j < NSLOT; j++) hit_j[j] = tgt[j][e] && pipe_valid_q[j];
    end
    ttg_first_set #(.N(NSLOT)) u_fst (.req(hit_j), .onehot(first_oh), .any(first_any));
    ttg_first_set #(.N(NSLOT)) u_dem (.req(hit_j & ~pipe_pf_a), .onehot(dem_oh), .any(dem_any));
    ttg_first_set #(.N(NSLOT)) u_ut  (.req(hit_j & pipe_utag_v_a), .onehot(ut_oh), .any(ut_any));
    ttg_onehot_mux #(.N(NSLOT), .W(2))      u_fvc  (.sel(first_oh), .data(pipe_vcolor_a),  .out(first_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(2))      u_dvc  (.sel(dem_oh),   .data(pipe_vcolor_a),  .out(dem_vc));
    ttg_onehot_mux #(.N(NSLOT), .W(UTAG_W)) u_fut  (.sel(first_oh), .data(pipe_utag_a),    .out(first_ut));
    ttg_onehot_mux #(.N(NSLOT), .W(UTAG_W)) u_aut  (.sel(ut_oh),    .data(pipe_utag_a),    .out(any_ut));
    ttg_onehot_mux #(.N(NSLOT), .W(12))     u_fpch (.sel(first_oh), .data(pipe_pc_hash_q), .out(first_pch));
    assign first_pf     = |(first_oh & pipe_pf_a);
    assign first_nf     = |(first_oh & pipe_nofill_a);
    assign first_de     = |(first_oh & pipe_dirty_evict_seen_q);
    assign first_de_now = |(first_oh & de_match_pipe);
    assign first_utv    = |(first_oh & pipe_utag_v_a);
    assign de_match_e[e] = alloc_en[e] ? first_de_now : de_match_ent[e];

    always_comb begin
      if (alloc_en[e] && first_any) begin
        s0_pc_hash[e]    = first_pch;
        s0_de_seen[e]    = first_de;
        s0_syn_wait[e]   = first_de;
        s0_utag_v[e]     = first_utv || ut_any;
        s0_utag[e]       = first_utv ? first_ut : (ut_any ? any_ut : '0);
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
        s0_utag_v[e]     = utag_v_a[e];
        s0_utag[e]       = utag_a[e];
        s0_probe_done[e] = probe_done_a[e];
        s0_syn_wait[e]   = syn_wait_a[e];
        s0_de_seen[e]    = de_seen_a[e];
      end else begin
        s0_pc_hash[e]    = pc_hash_q[e];
        s0_syn_wait[e]   = syn_wait_a[e];
        s0_de_seen[e]    = de_seen_a[e];
        s0_utag_v[e]     = utag_v_a[e] || ut_any;
        s0_utag[e]       = utag_v_a[e] ? utag_a[e] : (ut_any ? any_ut : utag_a[e]);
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
  logic [MSHR_N-1:0] valid_d, issued_d, pf_d, nofill_d, utag_v_d;
  logic [MSHR_N-1:0] probe_done_d, syn_wait_d, discard_d, de_seen_d;
  logic [1:0]        vcolor_d  [MSHR_N];
  logic [UTAG_W-1:0] utag_d    [MSHR_N];
  logic [11:0]       pc_hash_d [MSHR_N];
  logic              hold_valid_d;
  logic [MSHR_IDW-1:0] hold_id_d;
  logic [NSLOT-1:0]  pipe_de_seen_d;

  always_comb begin
    logic evict_hit_now, syn_hit_now, hold_de_hit, hold_valid_s1;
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
      utag_v_d[e]     = s0_utag_v[e];
      utag_d[e]       = s0_utag[e];
      probe_done_d[e] = s0_probe_done[e];
      syn_wait_d[e]   = s0_syn_wait[e];
      discard_d[e]    = discard_a[e];
      de_seen_d[e]    = s0_de_seen[e];
      pc_hash_d[e]    = s0_pc_hash[e];
    end

    // Step 1: fill_done release (purely on existing valid_a & issued_a -> zero u_alloc dependency)
    exist_valid_s1 = valid_a;
    if (fill_rel) begin
      exist_valid_s1[fill_id] = 1'b0;
      valid_d[fill_id]        = 1'b0;
      issued_d[fill_id]       = 1'b0;
      pf_d[fill_id]           = 1'b0;
      nofill_d[fill_id]       = 1'b0;
      vcolor_d[fill_id]       = 2'd0;
      utag_v_d[fill_id]       = 1'b0;
      utag_d[fill_id]         = '0;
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
  logic [MSHR_IDW:0] n_valid_d;
  ttg_popcount #(.N(MSHR_N)) u_cnt_d (.bits(valid_d), .count(n_valid_d));

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      valid_q                 <= '0;
      n_valid_q               <= '0;
      issued_q                <= '0;
      mdirty_q                <= '0;
      st_pool_valid_q         <= '0;
      n_st_pool_q             <= '0;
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
      pipe_utag_v_q           <= '0;
      pipe_dirty_evict_seen_q <= '0;
      utag_v_q                <= '0;
      for (int e = 0; e < MSHR_N; e++) begin
        vcolor_q[e] <= 2'd0;
        utag_q[e]   <= '0;
      end
    end else begin
      valid_q                 <= valid_d;
      n_valid_q               <= n_valid_d;
      issued_q                <= issued_d;
      mdirty_q                <= mdirty_d;
      st_pool_valid_q         <= st_pool_valid_d;
      n_st_pool_q             <= n_st_pool_d;
      pf_q                    <= pf_d;
      nofill_q                <= nofill_d;
      utag_v_q                <= utag_v_d;
      probe_done_q            <= probe_done_d;
      syn_wait_wb_q           <= syn_wait_d;
      discard_spec_q          <= discard_d;
      dirty_evict_seen_q      <= de_seen_d;
      hold_valid_q            <= hold_valid_d;
      hold_id_q               <= hold_id_d;
      for (int e = 0; e < MSHR_N; e++) begin
        vcolor_q[e] <= vcolor_d[e];
        utag_q[e]   <= utag_d[e];
      end
      pipe_valid_q            <= req_valid;
      pipe_dirty_evict_seen_q <= pipe_de_seen_d;
      // Payload bits are only consumed when pipe_valid_q[k]==1; unconditional load removes req_valid enable fanout!
      pipe_pf_q               <= req_pf;
      pipe_nofill_q           <= req_nofill;
      pipe_utag_v_q           <= req_utag_v;
    end
  end

  always_ff @(posedge clk) begin
    for (int e = 0; e < MSHR_N; e++) begin
      if (alloc_en[e]) begin
        line_q[e]    <= alloc_line[e];
        pc_hash_q[e] <= pc_hash_d[e];
      end
      if (st_tgt_oh[e] && st_tgt_need_alloc) begin
        mst_id_q[e] <= st_pool_alloc_id;
      end
    end
    for (int s = 0; s < ST_POOL_N; s++) begin
      if (st_pool_wr_oh[s]) begin
        st_pool_data_q[s] <= st_pool_data_d[s];
        st_pool_strb_q[s] <= st_pool_strb_d[s];
      end
    end
    if (take_h) begin
      hold_data_q <= ax_resp_data;
    end
    for (int k = 0; k < NSLOT; k++) begin
      pipe_line_q[k]    <= req_line[k];
      pipe_vcolor_q[k]  <= req_vcolor[k];
      pipe_utag_q[k]    <= req_utag[k];
      pipe_pc_hash_q[k] <= req_pc_hash[k];
    end
    for (int p = 0; p < NST; p++) begin
      pipe_data_q[p] <= req_data[p];
      pipe_strb_q[p] <= req_strb[p];
    end
  end

`ifndef SYNTHESIS
  // Structural invariants: pure-FF fr_valid/fr_vcolor, no same-cycle AR-accept + R-resp on same ID, exact n_valid_q
  assert property (@(posedge clk) disable iff (!rst_n)
    hold_valid_q |-> (valid_q[hold_id_q] && issued_q[hold_id_q] && !nofill_q[hold_id_q] &&
                      !discard_spec_q[hold_id_q] && !rel_nf[hold_id_q]));
  assert property (@(posedge clk) disable iff (!rst_n)
    !(ax_resp_valid && ax_req_accepted && (ax_resp_id == ax_req_accepted_id) &&
      id_in_range && valid_q[resp_idx] && !issued_q[resp_idx]));
  assert property (@(posedge clk) disable iff (!rst_n)
    n_valid_q == (MSHR_IDW + 1)'($countones(valid_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    free == (((CNT_W'($countones(valid_a)) + CNT_W'(n_pipe)) >= CNT_W'(MSHR_N))
             ? '0 : (CNT_W'(MSHR_N) - CNT_W'($countones(valid_a)) - CNT_W'(n_pipe))));
  // Wave 9 T7 SVA invariants: discard_spec implies syn_wait/dirty_evict; decoupled ax_req matches original send_in
  logic [MSHR_N-1:0] _sva_send_in_ref, _sva_dem_oh_ref, _sva_any_oh_ref, _sva_send_oh_ref;
  logic              _sva_dem_any_ref, _sva_any_ref;
  assign _sva_send_in_ref = valid_a & ~issued_a & ~syn_wait_a & ~discard_a & ~de_seen_a;
  ttg_first_set #(.N(MSHR_N)) u_sva_sdem (
    .req(_sva_send_in_ref & ~pf_a), .onehot(_sva_dem_oh_ref), .any(_sva_dem_any_ref)
  );
  ttg_first_set #(.N(MSHR_N)) u_sva_sany (.req(_sva_send_in_ref),         .onehot(_sva_any_oh_ref), .any(_sva_any_ref));
  assign _sva_send_oh_ref = _sva_dem_any_ref ? _sva_dem_oh_ref : _sva_any_oh_ref;
  assert property (@(posedge clk) disable iff (!rst_n)
    (discard_spec_q & ~(syn_wait_wb_q | dirty_evict_seen_q)) == '0);
  assert property (@(posedge clk) disable iff (!rst_n)
    (ax_req_valid == _sva_any_ref) &&
    ((acc_hits_best1 ? best2_oh : best1_oh) == _sva_send_oh_ref));
  // A7 SVA invariants: store-merge pool bijection, no leak, no overflow, fill_rel exclusivity
  assert property (@(posedge clk) disable iff (!rst_n)
    n_st_pool_q == ST_POOL_CNT_W'($countones(st_pool_valid_q)));
  assert property (@(posedge clk) disable iff (!rst_n)
    (mdirty_q & ~valid_q) == '0);
  assert property (@(posedge clk) disable iff (!rst_n)
    $countones(st_pool_valid_q) == $countones(valid_q & mdirty_q));
  assert property (@(posedge clk) disable iff (!rst_n)
    st_tgt_need_alloc |-> st_pool_alloc_avail);
  assert property (@(posedge clk) disable iff (!rst_n)
    !(fill_rel && st_tgt_oh[fill_id]));
  assert property (@(posedge clk) disable iff (!rst_n)
    (rel_nf & mdirty_q) == '0);
  assert property (@(posedge clk) disable iff (!rst_n)
    (st_pool_alloc_set & st_pool_rel_clr) == '0);
  for (genvar e1 = 0; e1 < MSHR_N; e1++) begin : g_sva_st_own
    assert property (@(posedge clk) disable iff (!rst_n)
      mdirty_q[e1] |-> st_pool_valid_q[mst_id_q[e1]]);
    for (genvar e2 = e1 + 1; e2 < MSHR_N; e2++) begin : g_sva_st_uniq
      assert property (@(posedge clk) disable iff (!rst_n)
        !(mdirty_q[e1] && mdirty_q[e2] && (mst_id_q[e1] == mst_id_q[e2])));
    end
  end
`endif

endmodule
`default_nettype wire
