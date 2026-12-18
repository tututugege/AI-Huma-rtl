`default_nettype none
// Standalone randomized RTL-vs-golden equivalence test for dcache_mshr (Wave 3C W13A).
// Verifies removed acc_e from resp_match (with SVA + fault injection), decoupled n_valid_q / free,
// pure-FF ax_resp_ready, and full VIPT MSHR state machine over 50,000 randomized stress cycles.
module tb_mshr_eq;
  import dcache_pkg::*;

  localparam int NCYC = 50000;

  logic                 clk = 1'b0;
  logic                 rst_n = 1'b0;
  always #5 clk = ~clk;

  logic                 ax_req_accepted;
  logic [7:0]           ax_req_accepted_id;
  logic                 ax_resp_valid;
  logic [7:0]           ax_resp_id;
  logic [LINE_BITS-1:0] ax_resp_data;
  logic [NSLOT-1:0]     find_en;
  logic [NSLOT-1:0]     find_pf;
  logic [LINE_W-1:0]    find_line   [NSLOT];
  logic [1:0]           find_vcolor [NSLOT];
  logic [NSLOT-1:0]     req_valid;
  logic [NSLOT-1:0]     req_pf;
  logic [NSLOT-1:0]     req_nofill;
  logic [LINE_W-1:0]    req_line    [NSLOT];
  logic [1:0]           req_vcolor  [NSLOT];
  logic [11:0]          req_pc_hash [NSLOT];
  logic [LINE_BITS-1:0]  req_data   [NST];
  logic [LINE_BYTES-1:0] req_strb   [NST];
  logic                 fill_done;
  logic [MSHR_IDW-1:0]  fill_id;
  logic                 probe_valid;
  logic [MSHR_IDW-1:0]  probe_id;
  logic                 probe_done_in;
  logic                 probe_syn_dirty;
  logic                 dirty_evict_valid;
  logic [LINE_W-1:0]    dirty_evict_line;
  logic [MSHR_N-1:0]    wb_has_mask;
  logic [CNT_W-1:0]     free;
  logic [NSLOT-1:0]     find_hit;
  logic                 release_event;
  logic                 fr_valid;
  logic                 fr_pf;
  logic [MSHR_IDW-1:0]  fr_id;
  logic [LINE_W-1:0]    fr_line;
  logic [1:0]           fr_vcolor;
  logic                 fr_dirty;
  logic [LINE_BITS-1:0] fr_data;
  logic [MSHR_N-1:0]    mshr_valid_mask;
  logic [MSHR_N-1:0]    mshr_probe_need_mask;
  logic [LINE_W-1:0]    mshr_line_addr [MSHR_N];
  logic [1:0]           mshr_vcolor    [MSHR_N];
  logic                 ax_req_valid;
  logic [LINE_W-1:0]    ax_req_line;
  logic [MSHR_IDW-1:0]  ax_req_id;
  logic [11:0]          ax_req_pc_hash;
  logic                 ax_resp_ready;

  dcache_mshr u_dut (.*);

  // ---- Independent behavioral golden reference ----
  typedef struct {
    logic                 valid, issued, mdirty, pf, nofill;
    logic                 probe_done, syn_wait, discard, de_seen;
    logic [1:0]           vcolor;
    logic [LINE_W-1:0]    line;
    logic [11:0]          pch;
    logic [LINE_BITS-1:0] mdata;
    logic [LINE_BYTES-1:0] mstrb;
  } gm_e_t;

  gm_e_t g_e [MSHR_N];
  logic                 g_hold_v;
  logic [MSHR_IDW-1:0]  g_hold_id;
  logic [LINE_BITS-1:0] g_hold_data;

  logic [NSLOT-1:0]      g_pv, g_ppf, g_pnf, g_pde;
  logic [LINE_W-1:0]     g_pline [NSLOT];
  logic [1:0]            g_pvc   [NSLOT];
  logic [11:0]           g_ppch  [NSLOT];
  logic [LINE_BITS-1:0]  g_pdata [NST];
  logic [LINE_BYTES-1:0] g_pstrb [NST];

  // Golden comb outputs
  logic [CNT_W-1:0]     ref_free;
  logic [NSLOT-1:0]     ref_find_hit;
  logic                 ref_release_event;
  logic                 ref_fr_valid, ref_fr_pf, ref_fr_dirty;
  logic [MSHR_IDW-1:0]  ref_fr_id;
  logic [LINE_W-1:0]    ref_fr_line;
  logic [1:0]           ref_fr_vcolor;
  logic [LINE_BITS-1:0] ref_fr_data;
  logic [MSHR_N-1:0]    ref_valid_mask, ref_probe_need_mask;
  logic                 ref_ax_req_valid, ref_ax_resp_ready;
  logic [LINE_W-1:0]    ref_ax_req_line;
  logic [MSHR_IDW-1:0]  ref_ax_req_id;
  logic [11:0]          ref_ax_req_pc_hash;

  // Working copy for golden tick
  gm_e_t d_e [MSHR_N];
  logic                 d_hold_v;
  logic [MSHR_IDW-1:0]  d_hold_id;
  logic [LINE_BITS-1:0] d_hold_data;
  logic [NSLOT-1:0]     d_ppf, d_pnf;
  logic [1:0]           d_pvc [NSLOT];

  logic [63:0] rng = 64'h1357_9bdf_2468_ace0;
  function automatic logic [31:0] next_rand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  task automatic eval_golden_comb();
    int n_v, n_p;
    logic taken_r;
    logic pmh;
    int s_idx;

    for (int e = 0; e < MSHR_N; e++) d_e[e] = g_e[e];
    d_hold_v    = g_hold_v;
    d_hold_id   = g_hold_id;
    d_hold_data = g_hold_data;
    d_ppf       = g_ppf;
    d_pnf       = g_pnf;
    for (int p = 0; p < NSLOT; p++) d_pvc[p] = g_pvc[p];

    // Phase A: AXI accept & response (matching MSHR.cpp comb_inputs_axi)
    if (ax_req_accepted && ax_req_accepted_id < 8'(MSHR_N)) begin
      int ai = int'(ax_req_accepted_id);
      if (d_e[ai].valid && !d_e[ai].issued) begin
        d_e[ai].issued = 1'b1;
        if (d_e[ai].syn_wait || d_e[ai].de_seen) d_e[ai].discard = 1'b1;
      end
    end
    taken_r = 1'b0;
    ref_release_event = 1'b0;
    if (ax_resp_valid && ax_resp_id < 8'(MSHR_N)) begin
      int ri = int'(ax_resp_id);
      if (g_e[ri].valid && g_e[ri].issued) begin
        if (g_e[ri].discard) begin
          d_e[ri].issued  = 1'b0;
          d_e[ri].discard = 1'b0;
          taken_r = 1'b1;
        end else if (!g_hold_v) begin
          if (g_e[ri].nofill) begin
            d_e[ri] = '{default: '0};
            taken_r = 1'b1;
            ref_release_event = 1'b1;
          end else begin
            d_hold_v    = 1'b1;
            d_hold_id   = MSHR_IDW'(ri);
            d_hold_data = ax_resp_data;
            taken_r = 1'b1;
          end
        end
      end
    end
    ref_ax_resp_ready = ax_resp_valid ? taken_r : !g_hold_v;

    // Free count
    n_v = 0; n_p = 0;
    for (int e = 0; e < MSHR_N; e++) if (d_e[e].valid) n_v++;
    for (int p = 0; p < NSLOT; p++) if (g_pv[p]) n_p++;
    ref_free = ((n_v + n_p) >= MSHR_N) ? '0 : CNT_W'(MSHR_N - n_v - n_p);

    // Find & demand promotion
    for (int k = 0; k < NSLOT; k++) begin
      logic hit = 1'b0;
      if (find_en[k]) begin
        for (int e = 0; e < MSHR_N; e++) begin
          if (!hit && d_e[e].valid && d_e[e].line == find_line[k]) begin
            hit = 1'b1;
            if (d_e[e].pf && !find_pf[k]) begin
              if (d_e[e].nofill) begin
                d_e[e].vcolor     = find_vcolor[k];
                d_e[e].probe_done = 1'b0;
              end
              d_e[e].pf     = 1'b0;
              d_e[e].nofill = 1'b0;
            end
          end
        end
        if (!hit) begin
          for (int p = 0; p < NSLOT; p++) begin
            if (!hit && g_pv[p] && g_pline[p] == find_line[k]) begin
              hit = 1'b1;
              if (d_ppf[p] && !find_pf[k]) begin
                if (d_pnf[p]) d_pvc[p] = find_vcolor[k];
                d_ppf[p] = 1'b0;
                d_pnf[p] = 1'b0;
              end
            end
          end
        end
      end
      ref_find_hit[k] = hit;
    end

    // Probe masks & fill_req
    ref_valid_mask = '0;
    ref_probe_need_mask = '0;
    for (int e = 0; e < MSHR_N; e++) begin
      ref_valid_mask[e] = d_e[e].valid;
      ref_probe_need_mask[e] = d_e[e].valid && !d_e[e].probe_done && !d_e[e].syn_wait && !d_e[e].nofill;
    end
    pmh = 1'b0;
    for (int p = 0; p < NSLOT; p++) begin
      if (g_pv[p] && g_pline[p] == g_e[g_hold_id].line) pmh = 1'b1;
    end
    ref_fr_valid = g_hold_v && !pmh && g_e[g_hold_id].probe_done &&
                   !g_e[g_hold_id].syn_wait && !g_e[g_hold_id].discard;
    ref_fr_id     = g_hold_id;
    ref_fr_pf     = d_e[g_hold_id].pf;
    ref_fr_line   = g_e[g_hold_id].line;
    ref_fr_vcolor = g_e[g_hold_id].vcolor;
    ref_fr_dirty  = g_e[g_hold_id].mdirty;
    ref_fr_data   = g_hold_data;
    for (int b = 0; b < LINE_BYTES; b++) begin
      if (g_e[g_hold_id].mstrb[b]) ref_fr_data[8*b +: 8] = g_e[g_hold_id].mdata[8*b +: 8];
    end

    // AXI AR
    s_idx = -1;
    for (int pass = 0; pass < 2 && s_idx == -1; pass++) begin
      for (int e = 0; e < MSHR_N && s_idx == -1; e++) begin
        if (d_e[e].valid && !d_e[e].issued && !d_e[e].syn_wait && !d_e[e].discard && !d_e[e].de_seen &&
            (d_e[e].pf == (pass == 1))) begin
          s_idx = e;
        end
      end
    end
    ref_ax_req_valid   = (s_idx != -1);
    ref_ax_req_id      = (s_idx != -1) ? MSHR_IDW'(s_idx) : '0;
    ref_ax_req_line    = (s_idx != -1) ? d_e[s_idx].line : '0;
    ref_ax_req_pc_hash = (s_idx != -1) ? d_e[s_idx].pch  : '0;
  endtask

  task automatic step_golden_seq();
    logic [NSLOT-1:0] next_pde;
    // Step 0: alloc/merge g_pv
    for (int p = 0; p < NSLOT; p++) begin
      if (g_pv[p]) begin
        int idx = -1;
        for (int e = 0; e < MSHR_N; e++) if (d_e[e].valid && d_e[e].line == g_pline[p] && idx == -1) idx = e;
        if (idx == -1) begin
          for (int e = 0; e < MSHR_N; e++) if (!d_e[e].valid && idx == -1) idx = e;
          if (idx != -1) begin
            d_e[idx] = '{default: '0};
            d_e[idx].valid      = 1'b1;
            d_e[idx].line       = g_pline[p];
            d_e[idx].pch        = g_ppch[p];
            d_e[idx].pf         = d_ppf[p];
            d_e[idx].nofill     = d_pnf[p];
            d_e[idx].vcolor     = d_pvc[p];
            d_e[idx].de_seen    = g_pde[p];
            d_e[idx].syn_wait   = g_pde[p];
            d_e[idx].probe_done = d_pnf[p] && !g_pde[p];
          end
        end
        if (idx != -1) begin
          if (d_e[idx].pf && !d_ppf[p]) begin
            if (d_e[idx].nofill) begin
              d_e[idx].vcolor     = d_pvc[p];
              d_e[idx].probe_done = 1'b0;
            end
            d_e[idx].pf     = 1'b0;
            d_e[idx].nofill = 1'b0;
          end
          if (p >= NLD) begin
            int sp = p - NLD;
            d_e[idx].mdirty = 1'b1;
            d_e[idx].mstrb  = d_e[idx].mstrb | g_pstrb[sp];
            for (int b = 0; b < LINE_BYTES; b++) begin
              if (g_pstrb[sp][b]) d_e[idx].mdata[8*b +: 8] = g_pdata[sp][8*b +: 8];
            end
          end
        end
      end
    end
    // Step 1: fill_done
    if (fill_done && g_hold_v && g_hold_id == fill_id && g_e[fill_id].valid && d_e[fill_id].issued) begin
      d_e[fill_id] = '{default: '0};
      if (d_hold_v && d_hold_id == fill_id) begin
        d_hold_v = 1'b0; d_hold_id = '0;
      end
    end
    // Step 2: WB drain release
    for (int e = 0; e < MSHR_N; e++) begin
      logic eh = dirty_evict_valid && (d_e[e].line == dirty_evict_line);
      logic sh = probe_valid && probe_syn_dirty && (probe_id == MSHR_IDW'(e));
      if (d_e[e].valid && d_e[e].syn_wait && !d_e[e].discard && !d_e[e].issued && !eh && !sh && !wb_has_mask[e]) begin
        d_e[e].syn_wait   = 1'b0;
        d_e[e].de_seen    = 1'b0;
        d_e[e].probe_done = 1'b1;
      end
    end
    // Step 3: dirty_evict snoop
    next_pde = '0;
    if (dirty_evict_valid) begin
      if (d_hold_v && d_e[d_hold_id].valid && d_e[d_hold_id].line == dirty_evict_line) begin
        d_hold_v = 1'b0;
        d_e[d_hold_id].issued  = 1'b0;
        d_e[d_hold_id].discard = 1'b0;
        d_hold_id = '0;
      end
      for (int e = 0; e < MSHR_N; e++) begin
        if (d_e[e].valid && d_e[e].line == dirty_evict_line) begin
          d_e[e].de_seen    = 1'b1;
          d_e[e].syn_wait   = 1'b1;
          d_e[e].probe_done = 1'b0;
          if (d_e[e].issued) d_e[e].discard = 1'b1;
        end
      end
      for (int p = 0; p < NSLOT; p++) begin
        if (req_valid[p] && req_line[p] == dirty_evict_line) next_pde[p] = 1'b1;
      end
    end
    // Step 4: probe feedback
    if (probe_valid && d_e[probe_id].valid) begin
      if (probe_syn_dirty) begin
        d_e[probe_id].syn_wait   = 1'b1;
        d_e[probe_id].probe_done = 1'b0;
        if (d_hold_v && d_hold_id == probe_id) begin
          d_hold_v = 1'b0; d_hold_id = '0;
          d_e[probe_id].issued  = 1'b0;
          d_e[probe_id].discard = 1'b0;
        end else if (d_e[probe_id].issued) begin
          d_e[probe_id].discard = 1'b1;
        end
      end else if (probe_done_in) begin
        if (!d_e[probe_id].syn_wait && !d_e[probe_id].de_seen && !d_e[probe_id].discard) begin
          d_e[probe_id].probe_done = 1'b1;
        end
      end
    end

    for (int e = 0; e < MSHR_N; e++) g_e[e] = d_e[e];
    g_hold_v    = d_hold_v;
    g_hold_id   = d_hold_id;
    g_hold_data = d_hold_data;
    g_pv        = req_valid;
    g_pde       = next_pde;
    for (int k = 0; k < NSLOT; k++) if (req_valid[k]) begin
      g_ppf[k]   = req_pf[k];
      g_pnf[k]   = req_nofill[k];
      g_pline[k] = req_line[k];
      g_pvc[k]   = req_vcolor[k];
      g_ppch[k]  = req_pc_hash[k];
    end
    for (int p = 0; p < NST; p++) if (req_valid[NLD+p]) begin
      g_pdata[p] = req_data[p];
      g_pstrb[p] = req_strb[p];
    end
  endtask

  int cnt_nf = 0, cnt_disc = 0, cnt_hold = 0, cnt_fill = 0, cnt_de = 0;
  bit inj_same_cyc = 1'b0;

  initial begin
    inj_same_cyc = $test$plusargs("INJ_SAME_CYC_AR_R");
    ax_req_accepted = 1'b0; ax_req_accepted_id = '0;
    ax_resp_valid = 1'b0; ax_resp_id = '0; ax_resp_data = '0;
    find_en = '0; find_pf = '0;
    req_valid = '0; req_pf = '0; req_nofill = '0;
    fill_done = 1'b0; fill_id = '0;
    probe_valid = 1'b0; probe_id = '0; probe_done_in = 1'b0; probe_syn_dirty = 1'b0;
    dirty_evict_valid = 1'b0; dirty_evict_line = '0; wb_has_mask = '0;
    for (int k = 0; k < NSLOT; k++) begin
      find_line[k] = '0; find_vcolor[k] = '0;
      req_line[k] = '0; req_vcolor[k] = '0; req_pc_hash[k] = '0;
    end
    for (int p = 0; p < NST; p++) begin
      req_data[p] = '0; req_strb[p] = '0;
    end
    for (int e = 0; e < MSHR_N; e++) g_e[e] = '{default: '0};
    g_hold_v = 1'b0; g_hold_id = '0; g_hold_data = '0;
    g_pv = '0; g_ppf = '0; g_pnf = '0; g_pde = '0;

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      int iss_list [MSHR_N], iss_n;
      int uniss_list [MSHR_N], uniss_n;
      int valid_list [MSHR_N], valid_n;
      int pe, budget;
      @(negedge clk);

      // Collect current issued / unissued entries from g_e
      iss_n = 0; uniss_n = 0; valid_n = 0;
      for (int e = 0; e < MSHR_N; e++) begin
        if (g_e[e].valid) begin
          valid_list[valid_n++] = e;
          if (g_e[e].issued) iss_list[iss_n++] = e;
          else               uniss_list[uniss_n++] = e;
        end
      end

      // Drive AR accept on an unissued entry (or random)
      ax_req_accepted = 1'b0;
      ax_req_accepted_id = '0;
      if (uniss_n > 0 && (next_rand() % 10 < 6)) begin
        ax_req_accepted    = 1'b1;
        ax_req_accepted_id = 8'(uniss_list[next_rand() % uniss_n]);
      end

      // Drive R response on an ALREADY-issued entry (architectural L2 latency >= 4c!)
      ax_resp_valid = 1'b0;
      ax_resp_id    = '0;
      for (int w = 0; w < 16; w++) ax_resp_data[32*w +: 32] = next_rand();
      if (inj_same_cyc && ax_req_accepted && cyc > 20) begin
        // Deliberately inject illegal same-cycle AR accept + R resp on same ID -> MUST trigger SVA!
        ax_resp_valid = 1'b1;
        ax_resp_id    = ax_req_accepted_id;
      end else if (iss_n > 0 && (next_rand() % 10 < 5)) begin
        ax_resp_valid = 1'b1;
        ax_resp_id    = 8'(iss_list[next_rand() % iss_n]);
      end else if (next_rand() % 20 == 0) begin
        // Out-of-range or non-matching resp_id test
        ax_resp_valid = 1'b1;
        ax_resp_id    = 8'(16 + (next_rand() % 4));
      end

      // Find / promote
      for (int k = 0; k < NSLOT; k++) begin
        find_en[k]     = (next_rand() % 10 < 4);
        find_pf[k]     = (k < NLD) && (next_rand() % 4 == 0);
        find_line[k]   = LINE_W'(next_rand() % 24);
        find_vcolor[k] = 2'(next_rand() & 3);
      end

      // Settle Phase A so we know free & fr_valid cleanly
      #1;
      eval_golden_comb();

      // Legal fill_done (only when ref_fr_valid)
      fill_done = ref_fr_valid && (next_rand() % 10 < 7);
      fill_id   = ref_fr_id;

      // Legal probe feedback (only on existing valid entries, not filled this cycle)
      probe_valid     = 1'b0;
      probe_id        = '0;
      probe_done_in   = 1'b0;
      probe_syn_dirty = 1'b0;
      if (valid_n > 0 && (next_rand() % 10 < 5)) begin
        pe = valid_list[next_rand() % valid_n];
        if (!(fill_done && pe == int'(fill_id))) begin
          probe_valid     = 1'b1;
          probe_id        = MSHR_IDW'(pe);
          probe_syn_dirty = (next_rand() % 6 == 0);
          probe_done_in   = !probe_syn_dirty;
        end
      end

      dirty_evict_valid = (next_rand() % 10 < 2);
      dirty_evict_line  = LINE_W'(next_rand() % 24);
      wb_has_mask       = MSHR_N'(next_rand());

      // Legal req_valid (respecting ref_free so MSHR never overflows!)
      budget = int'(ref_free);
      req_valid  = '0;
      req_pf     = '0;
      req_nofill = '0;
      for (int k = 0; k < NSLOT; k++) begin
        req_line[k]    = LINE_W'(next_rand() % 24);
        req_vcolor[k]  = 2'(next_rand() & 3);
        req_pc_hash[k] = 12'(next_rand());
        if (budget > 0 && (next_rand() % 10 < 4)) begin
          req_valid[k]  = 1'b1;
          req_pf[k]     = (k < NLD) && (next_rand() % 2 == 0);
          req_nofill[k] = req_pf[k] && (next_rand() % 5 < 3);
          budget--;
        end
      end
      for (int p = 0; p < NST; p++) begin
        for (int w = 0; w < 16; w++) req_data[p][32*w +: 32] = next_rand();
        req_strb[p] = {next_rand(), next_rand()};
      end

      #1;
      eval_golden_comb();

      if (free !== ref_free) begin
        $display("FAIL cyc=%0d free got=%0d ref=%0d", cyc, free, ref_free); $fatal(1);
      end
      if (find_hit !== ref_find_hit) begin
        $display("FAIL cyc=%0d find_hit got=%b ref=%b", cyc, find_hit, ref_find_hit); $fatal(1);
      end
      if (release_event !== ref_release_event) begin
        $display("FAIL cyc=%0d release_event got=%b ref=%b", cyc, release_event, ref_release_event); $fatal(1);
      end
      if (fr_valid !== ref_fr_valid) begin
        $display("FAIL cyc=%0d fr_valid got=%b ref=%b", cyc, fr_valid, ref_fr_valid); $fatal(1);
      end
      if (ref_fr_valid && (fr_id !== ref_fr_id || fr_pf !== ref_fr_pf || fr_line !== ref_fr_line ||
                           fr_vcolor !== ref_fr_vcolor || fr_dirty !== ref_fr_dirty || fr_data !== ref_fr_data)) begin
        $display("FAIL cyc=%0d fr payload mismatch", cyc); $fatal(1);
      end
      if (mshr_valid_mask !== ref_valid_mask || mshr_probe_need_mask !== ref_probe_need_mask) begin
        $display("FAIL cyc=%0d mask mismatch vm=%b/%b pnm=%b/%b",
                 cyc, mshr_valid_mask, ref_valid_mask, mshr_probe_need_mask, ref_probe_need_mask);
        $fatal(1);
      end
      if (ax_req_valid !== ref_ax_req_valid || ax_resp_ready !== ref_ax_resp_ready) begin
        $display("FAIL cyc=%0d ax_ctrl mismatch req_v=%b/%b resp_r=%b/%b",
                 cyc, ax_req_valid, ref_ax_req_valid, ax_resp_ready, ref_ax_resp_ready);
        $fatal(1);
      end
      if (ref_ax_req_valid && (ax_req_id !== ref_ax_req_id || ax_req_line !== ref_ax_req_line ||
                               ax_req_pc_hash !== ref_ax_req_pc_hash)) begin
        $display("FAIL cyc=%0d ax_req payload mismatch", cyc); $fatal(1);
      end

      if (release_event) cnt_nf++;
      if (ax_resp_valid && ax_resp_ready && ax_resp_id < 8'(MSHR_N) && g_e[ax_resp_id].discard) cnt_disc++;
      if (fr_valid) cnt_hold++;
      if (fill_done) cnt_fill++;
      if (dirty_evict_valid) cnt_de++;

      @(posedge clk);
      step_golden_seq();
    end

    if (inj_same_cyc) begin
      $display("FAIL tb_mshr_eq: +INJ_SAME_CYC_AR_R was NOT caught by SVA!");
      $fatal(1);
    end
    $display("PASS tb_mshr_eq: %0d cyc 0 mismatches (nf=%0d disc=%0d fr=%0d fill=%0d de=%0d)",
             NCYC, cnt_nf, cnt_disc, cnt_hold, cnt_fill, cnt_de);
    if (cnt_nf < 100 || cnt_disc < 20 || cnt_fill < 100) begin
      $display("FAIL tb_mshr_eq: insufficient stress coverage!");
      $fatal(1);
    end
    $finish;
  end
endmodule
`default_nettype wire
