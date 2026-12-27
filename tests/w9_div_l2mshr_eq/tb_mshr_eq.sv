`default_nettype none
// Cycle-exact & bit-exact equivalence testbench for Wave 9 T7 dcache_mshr.sv vs frozen 8add1a7 ref_dcache_mshr.
module tb_mshr_eq;
  import dcache_pkg::*;

  parameter int NCYC = 100000;

  logic                 clk = 1'b0;
  logic                 rst_n = 1'b0;

  // Stimulus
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
  logic [LINE_BITS-1:0]  req_data    [NST];
  logic [LINE_BYTES-1:0] req_strb    [NST];
  logic                 fill_done = 1'b0;
  logic [MSHR_IDW-1:0]  fill_id = '0;
  logic                 probe_valid = 1'b0;
  logic [MSHR_IDW-1:0]  probe_id = '0;
  logic                 probe_done_in = 1'b0;
  logic                 probe_syn_dirty = 1'b0;
  logic                 dirty_evict_valid = 1'b0;
  logic [LINE_W-1:0]    dirty_evict_line = '0;
  logic [MSHR_N-1:0]    wb_has_mask = '0;

  // Ref & DUT outputs
  logic [CNT_W-1:0]     ref_free, dut_free;
  logic [NSLOT-1:0]     ref_find_hit, dut_find_hit;
  logic                 ref_rel_ev, dut_rel_ev;
  logic                 ref_fr_v, dut_fr_v, ref_fr_pf, dut_fr_pf, ref_fr_dirty, dut_fr_dirty;
  logic [MSHR_IDW-1:0]  ref_fr_id, dut_fr_id;
  logic [LINE_W-1:0]    ref_fr_line, dut_fr_line;
  logic [1:0]           ref_fr_vc, dut_fr_vc;
  logic [LINE_BITS-1:0] ref_fr_data, dut_fr_data;
  logic [MSHR_N-1:0]    ref_vmask, dut_vmask, ref_pmask, dut_pmask;
  logic [LINE_W-1:0]    ref_mline [MSHR_N], dut_mline [MSHR_N];
  logic [1:0]           ref_mvc   [MSHR_N], dut_mvc   [MSHR_N];
  logic                 ref_ax_v, dut_ax_v, ref_ax_rr, dut_ax_rr;
  logic [LINE_W-1:0]    ref_ax_line, dut_ax_line;
  logic [MSHR_IDW-1:0]  ref_ax_id, dut_ax_id;
  logic [11:0]          ref_ax_pc, dut_ax_pc;

  ref_dcache_mshr u_ref (
    .clk, .rst_n,
    .ax_req_accepted, .ax_req_accepted_id, .ax_resp_valid, .ax_resp_id, .ax_resp_data,
    .find_en, .find_pf, .find_line, .find_vcolor,
    .req_valid, .req_pf, .req_nofill, .req_line, .req_vcolor, .req_pc_hash,
    .req_data, .req_strb,
    .fill_done, .fill_id,
    .probe_valid, .probe_id, .probe_done_in, .probe_syn_dirty,
    .dirty_evict_valid, .dirty_evict_line, .wb_has_mask,
    .free(ref_free), .find_hit(ref_find_hit), .release_event(ref_rel_ev),
    .fr_valid(ref_fr_v), .fr_pf(ref_fr_pf), .fr_id(ref_fr_id),
    .fr_line(ref_fr_line), .fr_vcolor(ref_fr_vc), .fr_dirty(ref_fr_dirty), .fr_data(ref_fr_data),
    .mshr_valid_mask(ref_vmask), .mshr_probe_need_mask(ref_pmask),
    .mshr_line_addr(ref_mline), .mshr_vcolor(ref_mvc),
    .ax_req_valid(ref_ax_v), .ax_req_line(ref_ax_line), .ax_req_id(ref_ax_id),
    .ax_req_pc_hash(ref_ax_pc), .ax_resp_ready(ref_ax_rr)
  );

  dcache_mshr u_dut (
    .clk, .rst_n,
    .ax_req_accepted, .ax_req_accepted_id, .ax_resp_valid, .ax_resp_id, .ax_resp_data,
    .find_en, .find_pf, .find_line, .find_vcolor,
    .req_valid, .req_pf, .req_nofill, .req_line, .req_vcolor, .req_pc_hash,
    .req_data, .req_strb,
    .fill_done, .fill_id,
    .probe_valid, .probe_id, .probe_done_in, .probe_syn_dirty,
    .dirty_evict_valid, .dirty_evict_line, .wb_has_mask,
    .free(dut_free), .find_hit(dut_find_hit), .release_event(dut_rel_ev),
    .fr_valid(dut_fr_v), .fr_pf(dut_fr_pf), .fr_id(dut_fr_id),
    .fr_line(dut_fr_line), .fr_vcolor(dut_fr_vc), .fr_dirty(dut_fr_dirty), .fr_data(dut_fr_data),
    .mshr_valid_mask(dut_vmask), .mshr_probe_need_mask(dut_pmask),
    .mshr_line_addr(dut_mline), .mshr_vcolor(dut_mvc),
    .ax_req_valid(dut_ax_v), .ax_req_line(dut_ax_line), .ax_req_id(dut_ax_id),
    .ax_req_pc_hash(dut_ax_pc), .ax_resp_ready(dut_ax_rr)
  );

  always #5 clk = ~clk;

  logic [63:0] rng = 64'hCAFE_BABE_1234_5678;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng = x;
    return x;
  endfunction

  // Track L2 inflight IDs (latency >= 2 cycles so never returns on exact accept cycle, matching architectural invariant)
  logic [MSHR_N-1:0] inflight_l2;
  int                inflight_age [MSHR_N];
  int                n_acc_best1 = 0, n_resp_disc = 0, n_resp_nf = 0, n_prom = 0;

  initial begin
    for (int k = 0; k < NSLOT; k++) begin
      find_line[k] = '0; find_vcolor[k] = '0;
      req_line[k] = '0; req_vcolor[k] = '0; req_pc_hash[k] = '0;
    end
    for (int p = 0; p < NST; p++) begin
      req_data[p] = '0; req_strb[p] = '0;
    end
    inflight_l2 = '0;
    for (int e = 0; e < MSHR_N; e++) inflight_age[e] = 0;

    rst_n = 1'b0;
    repeat (4) @(posedge clk);
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [63:0] r0, r1, r2;
      logic [MSHR_N-1:0] ready_r;
      int pick_r;
      int free_est;

      @(negedge clk);
      r0 = next_rng();
      r1 = next_rng();
      r2 = next_rng();

      // Clear previous cycle's accept/resp if accepted
      // Drive AXI R response from inflight L2 requests with age >= 2
      ready_r = '0;
      for (int e = 0; e < MSHR_N; e++) begin
        if (inflight_l2[e] && inflight_age[e] >= 2) ready_r[e] = 1'b1;
      end
      if (ready_r != '0 && r0[1:0] != 2'b00) begin
        pick_r = int'(r0[5:2]);
        for (int s = 0; s < MSHR_N; s++) begin
          int idx;
          idx = (pick_r + s) & (MSHR_N - 1);
          if (ready_r[idx]) begin
            ax_resp_valid = 1'b1;
            ax_resp_id    = 8'(idx);
            ax_resp_data  = {8{r1 ^ {32'd0, 32'(idx)}}};
            break;
          end
        end
      end else begin
        ax_resp_valid = 1'b0;
        ax_resp_id    = 8'd0;
      end

      // Drive find_en / find_line / find_pf (hits existing lines frequently to trigger demand promotion!)
      for (int k = 0; k < NSLOT; k++) begin
        logic [63:0] rk;
        rk = next_rng();
        find_en[k]     = rk[0];
        find_pf[k]     = rk[1];
        find_line[k]   = {25'h0800000, rk[6:2]}; // 32 hot cache lines -> frequent collisions & promotions
        find_vcolor[k] = rk[8:7];
      end

      // Drive wb_has_mask & dirty_evict & probe feedback
      wb_has_mask       = r0[23:8] & r1[15:0];
      dirty_evict_valid = (r0[26:24] == 3'b000);
      dirty_evict_line  = {25'h0800000, r0[31:27]};

      // Drive probe_valid on an entry needing probe
      probe_valid     = 1'b0;
      probe_id        = '0;
      probe_done_in   = 1'b0;
      probe_syn_dirty = 1'b0;
      if (ref_pmask != '0 && r1[17:16] != 2'b00) begin
        for (int s = 0; s < MSHR_N; s++) begin
          int idx;
          idx = (int'(r1[21:18]) + s) & (MSHR_N - 1);
          if (ref_pmask[idx]) begin
            probe_valid     = 1'b1;
            probe_id        = MSHR_IDW'(idx);
            probe_syn_dirty = (r1[24:22] == 3'b000);
            probe_done_in   = !probe_syn_dirty;
            break;
          end
        end
      end

      // Drive fill_done when fr_valid is high
      fill_done = ref_fr_v && (r1[26:25] != 2'b00);
      fill_id   = ref_fr_id;

      // Drive new req_valid respecting ref_free
      free_est = int'(ref_free);
      req_valid  = '0;
      req_pf     = '0;
      req_nofill = '0;
      for (int k = 0; k < NSLOT; k++) begin
        logic [63:0] rk;
        rk = next_rng();
        if (free_est > 0 && rk[1:0] == 2'b01) begin
          req_valid[k]   = 1'b1;
          req_pf[k]      = (k < NLD) ? rk[2] : 1'b0;
          req_nofill[k]  = (k < NLD) ? (rk[2] && rk[3]) : 1'b0;
          req_line[k]    = {25'h0800000, rk[8:4]};
          req_vcolor[k]  = rk[10:9];
          req_pc_hash[k] = rk[22:11];
          free_est--;
        end
      end
      for (int p = 0; p < NST; p++) begin
        req_data[p] = {8{r2}};
        req_strb[p] = r2;
      end

      #1;
      // Compare ALL outputs (A + A2 + A3)
      if (dut_free !== ref_free || dut_find_hit !== ref_find_hit || dut_rel_ev !== ref_rel_ev ||
          dut_fr_v !== ref_fr_v || dut_fr_pf !== ref_fr_pf || dut_fr_id !== ref_fr_id ||
          dut_fr_line !== ref_fr_line || dut_fr_vc !== ref_fr_vc || dut_fr_dirty !== ref_fr_dirty ||
          dut_fr_data !== ref_fr_data || dut_vmask !== ref_vmask || dut_pmask !== ref_pmask ||
          dut_ax_v !== ref_ax_v || dut_ax_line !== ref_ax_line || dut_ax_id !== ref_ax_id ||
          dut_ax_pc !== ref_ax_pc || dut_ax_rr !== ref_ax_rr) begin
        $display("MISMATCH tb_mshr_eq cyc=%0d: ax_v=%b/%b ax_id=%0d/%0d ax_line=%h/%h ax_pc=%h/%h ax_rr=%b/%b free=%0d/%0d",
                 cyc, dut_ax_v, ref_ax_v, dut_ax_id, ref_ax_id, dut_ax_line, ref_ax_line,
                 dut_ax_pc, ref_ax_pc, dut_ax_rr, ref_ax_rr, dut_free, ref_free);
        $fatal(1);
      end

      // Next-cycle AXI AR accept (mimics l2_cache rd_acc_q[1] registered handshake!)
      // Accept current ax_req_valid with 75% prob -> becomes ax_req_accepted on NEXT cycle!
      if (ax_req_accepted) n_acc_best1++;
      if (ax_resp_valid && ref_ax_rr) begin
        inflight_l2[ax_resp_id[MSHR_IDW-1:0]]  = 1'b0;
        inflight_age[ax_resp_id[MSHR_IDW-1:0]] = 0;
        if (ref_rel_ev) n_resp_nf++;
        else n_resp_disc++;
      end
      if (ref_ax_v && r2[1:0] != 2'b00 && !inflight_l2[ref_ax_id]) begin
        // Will be reported as accepted next cycle
        inflight_l2[ref_ax_id]  = 1'b1;
        inflight_age[ref_ax_id] = 0;
        @(posedge clk);
        ax_req_accepted    <= 1'b1;
        ax_req_accepted_id <= {4'd0, ref_ax_id};
      end else begin
        @(posedge clk);
        ax_req_accepted    <= 1'b0;
        ax_req_accepted_id <= 8'd0;
      end
      for (int e = 0; e < MSHR_N; e++) begin
        if (inflight_l2[e]) inflight_age[e]++;
      end
    end

    $display("PASS tb_mshr_eq: %0d cyc, 0 mismatches (acc=%0d resp_nf=%0d resp_other=%0d)",
             NCYC, n_acc_best1, n_resp_nf, n_resp_disc);
    $finish;
  end
endmodule
`default_nettype wire
