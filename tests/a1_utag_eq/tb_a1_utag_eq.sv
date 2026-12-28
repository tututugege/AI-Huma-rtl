// Directed unit & race verification for A1 L1D 10-bit utag Way-Prediction (Scheme A):
//   T1: Refill + 3-cycle fast utag hit (pa_known=0 in C1, DTLB PA verify in C2)
//   T2: 10-bit hash collision + utag_install_unique + utag_rep_q 1RW repair
//   T3: Dual-VA same-PA aliasing + utag_byp (utag_replayed_q) zero-livelock anti-ping-pong
//   T4: dcache_wb 1-cycle wb_fwd_q sideband (off 3c fast path) + SWB same-cycle forwarding
//   T5: ASID switch + !eff_tlb_ok zero side-effects + VIPT synonym eviction (SYN_EVICT_S2) 1RW safety
`default_nettype none

module tb_a1_utag_eq;
  import ttg_cfg_pkg::*;
  import dcache_pkg::*;
  import memcpu_pkg::*;
  import ttg_sram_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;

  logic                 ld_req_valid    [NLD];
  logic                 ld_req_pa_known [NLD];
  logic [PA_BITS-1:0]   ld_req_addr     [NLD];
  logic [31:0]          ld_req_id       [NLD];
  logic                 ld_req_replay   [NLD];
  logic [31:0]          ld_req_pc       [NLD];
  logic [38:0]          ld_req_va       [NLD];
  logic [UTAG_W-1:0]    ld_req_utag     [NLD];
  logic                 ld_req_utag_v   [NLD];
  logic                 ld_req_utag_byp [NLD];
  logic [NLD-1:0]       dtlb2dc_ok;
  logic [PA_BITS-1:0]   dtlb2dc_pa      [NLD];
  logic [15:0]          dtlb2dc_eff_asid;
  logic                 st_req_valid    [NST];
  logic [PA_BITS-1:0]   st_req_addr     [NST];
  logic [1:0]           st_req_vcolor   [NST];
  logic [UTAG_W-1:0]    st_req_utag     [NST];
  logic                 st_req_utag_v   [NST];
  logic [LINE_BITS-1:0] st_req_data     [NST];
  logic [LINE_BYTES-1:0] st_req_strb    [NST];
  logic [31:0]          st_req_id       [NST];
  logic [2:0]           icache_req;

  logic [2:0]           pmu_dc_ld_hit_q, pmu_dc_ld_miss_q;
  logic                 mshr_req_accepted, mshr_resp_valid;
  logic [7:0]           mshr_req_accepted_id, mshr_resp_id;
  logic [31:0]          mshr_resp_data [WORDS];
  logic                 wb_req_accepted, wb_resp_valid;

  logic                 ld_resp_valid     [NLD];
  logic [DW-1:0]        ld_resp_data      [NLD];
  logic [31:0]          ld_resp_id        [NLD];
  logic                 ld_resp_retry     [NLD];
  logic                 ld_resp_bconf     [NLD];
  logic [1:0]           ld_resp_replay    [NLD];
  logic                 s3_resp_valid       [NLD];
  logic [31:0]          s3_resp_id          [NLD];
  logic [1:0]           s3_resp_replay      [NLD];
  logic                 s3_resp_verify_fail [NLD];
  logic                 s3_resp_utag_misp   [NLD];
  logic                 s3_resp_wb_fwd      [NLD];
  logic                 s3_resp_tlb_cancel  [NLD];
  logic                 wb_fwd_valid      [NLD];
  logic [31:0]          wb_fwd_id         [NLD];
  logic [DW-1:0]        wb_fwd_data       [NLD];
  logic                 p3_wb_byp;
  logic [DW-1:0]        p3_wb_data;
  logic                 st_resp_valid     [NST];
  logic [1:0]           st_resp_replay    [NST];
  logic [31:0]          st_resp_id        [NST];
  logic                 ld_retry_busy     [NLD];
  logic                 st_retry_busy     [NST];
  logic                 mshr_fill;
  logic [PA_BITS-1:0]   mshr_fill_addr;
  logic                 dirty_evict_valid;
  logic [LINE_W-1:0]    dirty_evict_line;
  logic [WB_N-1:0]      wb_valid_mask;
  logic [LINE_W-1:0]    wb_line_addr      [WB_N];
  logic                 mshr_req_valid;
  logic [PA_BITS-1:0]   mshr_req_addr;
  logic [MSHR_IDW-1:0]  mshr_req_id;
  logic [11:0]          mshr_req_pc_hash;
  logic                 mshr_resp_ready;
  logic [NLD-1:0]       pf_xq_v, pf_xq_llc;
  logic [38:0]          pf_xq_va          [NLD];
  logic [2:0]           pf_xq_pop;
  logic [NLD-1:0]       pf_xans_v, pf_xans_llc, pf_xans_utag_v;
  logic [LINE_W-1:0]    pf_xans_line      [NLD];
  logic [1:0]           pf_xans_vcolor    [NLD];
  logic [UTAG_W-1:0]    pf_xans_utag      [NLD];
  logic                 wb_req_valid;
  logic [PA_BITS-1:0]   wb_req_addr;
  logic [31:0]          wb_req_data       [WORDS];
  logic                 ext_pf_valid, ext_pf_near_full;
  logic [LINE_W-1:0]    ext_pf_line;

  dcache u_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg(DEFAULT_SRAM_CFG),
    .ld_req_valid, .ld_req_pa_known, .ld_req_addr, .ld_req_id, .ld_req_replay,
    .ld_req_pc, .ld_req_va, .ld_req_utag, .ld_req_utag_v, .ld_req_utag_byp,
    .dtlb2dc_ok, .dtlb2dc_pa, .dtlb2dc_eff_asid,
    .st_req_valid, .st_req_addr, .st_req_vcolor, .st_req_utag, .st_req_utag_v,
    .st_req_data, .st_req_strb, .st_req_id,
    .icache_req,
    .pmu_dc_ld_hit_q, .pmu_dc_ld_miss_q,
    .mshr_req_accepted, .mshr_req_accepted_id, .mshr_resp_valid, .mshr_resp_id, .mshr_resp_data,
    .wb_req_accepted, .wb_resp_valid,
    .ld_resp_valid, .ld_resp_data, .ld_resp_id, .ld_resp_retry, .ld_resp_bconf, .ld_resp_replay,
    .s3_resp_valid, .s3_resp_id, .s3_resp_replay, .s3_resp_verify_fail,
    .s3_resp_utag_misp, .s3_resp_wb_fwd, .s3_resp_tlb_cancel,
    .wb_fwd_valid, .wb_fwd_id, .wb_fwd_data, .p3_wb_byp, .p3_wb_data,
    .st_resp_valid, .st_resp_replay, .st_resp_id,
    .ld_retry_busy, .st_retry_busy,
    .mshr_fill, .mshr_fill_addr,
    .dirty_evict_valid, .dirty_evict_line, .wb_valid_mask, .wb_line_addr,
    .mshr_req_valid, .mshr_req_addr, .mshr_req_id, .mshr_req_pc_hash, .mshr_resp_ready,
    .pf_xq_v, .pf_xq_va, .pf_xq_llc, .pf_xq_pop,
    .pf_xans_v, .pf_xans_line, .pf_xans_llc, .pf_xans_vcolor, .pf_xans_utag, .pf_xans_utag_v,
    .wb_req_valid, .wb_req_addr, .wb_req_data,
    .ext_pf_valid, .ext_pf_line, .ext_pf_near_full
  );

  // Simple backing memory model keyed by line PA[35:6] (associative array in sim)
  logic [511:0] mem [logic [LINE_W-1:0]];
  logic         hold_wb = 1'b0;
  logic         mshr_pend_v;
  logic [7:0]   mshr_pend_id;
  logic [LINE_W-1:0] mshr_pend_line;
  int           mshr_pend_cnt;
  int           mshr_alloc_cnt = 0;

  function automatic logic [511:0] make_line(input logic [PA_BITS-1:0] pa);
    logic [511:0] res;
    for (int w = 0; w < 8; w++) begin
      res[w*64 +: 64] = {32'(pa[35:6]), 24'hA1_BEEF, 8'(w)};
    end
    return res;
  endfunction

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      mshr_pend_v          <= 1'b0;
      mshr_req_accepted    <= 1'b0;
      mshr_req_accepted_id <= 8'd0;
      mshr_resp_valid      <= 1'b0;
      mshr_pend_cnt        <= 0;
      wb_req_accepted      <= 1'b0;
      wb_resp_valid        <= 1'b0;
      for (int w = 0; w < WORDS; w++) mshr_resp_data[w] <= 32'd0;
    end else begin
      mshr_req_accepted <= 1'b0;
      mshr_resp_valid   <= 1'b0;
      wb_req_accepted   <= 1'b0;
      wb_resp_valid     <= wb_req_accepted;
      if (wb_req_valid && !hold_wb && !wb_req_accepted) begin
        logic [511:0] wline;
        for (int w = 0; w < WORDS; w++) wline[w*32 +: 32] = wb_req_data[w];
        mem[wb_req_addr[PA_BITS-1:6]] = wline;
        wb_req_accepted <= 1'b1;
      end
      if (mshr_req_valid && !mshr_pend_v && !mshr_req_accepted) begin
        mshr_req_accepted    <= 1'b1;
        mshr_req_accepted_id <= 8'(mshr_req_id);
        mshr_pend_v          <= 1'b1;
        mshr_pend_id         <= 8'(mshr_req_id);
        mshr_pend_line       <= mshr_req_addr[PA_BITS-1:6];
        mshr_pend_cnt        <= 2;
        mshr_alloc_cnt       <= mshr_alloc_cnt + 1;
      end else if (mshr_pend_v) begin
        if (mshr_pend_cnt > 0) begin
          mshr_pend_cnt <= mshr_pend_cnt - 1;
        end else if (mshr_resp_ready) begin
          logic [511:0] rline;
          rline = mem.exists(mshr_pend_line) ? mem[mshr_pend_line] : make_line({mshr_pend_line, 6'd0});
          for (int w = 0; w < WORDS; w++) mshr_resp_data[w] <= rline[w*32 +: 32];
          mshr_resp_id    <= mshr_pend_id;
          mshr_resp_valid <= 1'b1;
          mshr_pend_v     <= 1'b0;
        end
      end
    end
  end

  task automatic clear_inputs();
    for (int i = 0; i < NLD; i++) begin
      ld_req_valid[i]    = 1'b0;
      ld_req_pa_known[i] = 1'b0;
      ld_req_addr[i]     = '0;
      ld_req_id[i]       = '0;
      ld_req_replay[i]   = 1'b0;
      ld_req_pc[i]       = '0;
      ld_req_va[i]       = '0;
      ld_req_utag[i]     = '0;
      ld_req_utag_v[i]   = 1'b0;
      ld_req_utag_byp[i] = 1'b0;
      dtlb2dc_ok[i]      = 1'b0;
      dtlb2dc_pa[i]      = '0;
      pf_xans_v[i]       = 1'b0;
      pf_xans_line[i]    = '0;
      pf_xans_llc[i]     = 1'b0;
      pf_xans_vcolor[i]  = '0;
      pf_xans_utag[i]    = '0;
      pf_xans_utag_v[i]  = 1'b0;
    end
    for (int s = 0; s < NST; s++) begin
      st_req_valid[s]  = 1'b0;
      st_req_addr[s]   = '0;
      st_req_vcolor[s] = '0;
      st_req_utag[s]   = '0;
      st_req_utag_v[s] = 1'b0;
      st_req_data[s]   = '0;
      st_req_strb[s]   = '0;
      st_req_id[s]     = '0;
    end
    icache_req       = 3'(NLD);
    pf_xq_pop        = '0;
    ext_pf_near_full = 1'b0;
  endtask

  // Issue 1 load on port 0: C1 launch -> C2 Track-1 fast_hit + DTLB sideband -> C3 Track-2 s3_resp -> C4 wb_fwd
  task automatic do_load0(
    input  logic [38:0]       va,
    input  logic [PA_BITS-1:0] pa,
    input  logic              pa_known,
    input  logic              tlb_ok,
    input  logic              utag_byp,
    input  logic [15:0]       asid,
    input  logic [31:0]       id,
    output logic              o_c2_v,
    output logic [63:0]       o_c2_data,
    output logic              o_s3_v,
    output logic [1:0]        o_s3_rep,
    output logic              o_s3_fail,
    output logic              o_s3_misp,
    output logic              o_s3_wbf,
    output logic              o_s3_tlbc,
    output logic              o_wbf_v,
    output logic [63:0]       o_wbf_data
  );
    // Cycle 1: launch (ZERO DTLB!)
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid   = asid;
    ld_req_valid[0]    = 1'b1;
    ld_req_pa_known[0] = pa_known;
    ld_req_addr[0]     = pa_known ? pa : '0;
    ld_req_va[0]       = va;
    ld_req_id[0]       = id;
    ld_req_utag[0]     = dcache_utag_hash(va[38:14], asid);
    ld_req_utag_v[0]   = 1'b1;
    ld_req_utag_byp[0] = utag_byp;
    @(posedge clk);

    // Cycle 2: Track-1 fast utag hit + DTLB sideband latched into s2s3_q FF D-pin
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid = asid;
    dtlb2dc_ok[0]    = tlb_ok;
    dtlb2dc_pa[0]    = pa;
    #1;
    o_c2_v    = ld_resp_valid[0];
    o_c2_data = ld_resp_data[0];
    @(posedge clk);

    // Cycle 3: Track-2 pure-FF PA verification response (dcache_s3_ld)
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid = asid;
    #1;
    o_s3_v    = s3_resp_valid[0];
    o_s3_rep  = s3_resp_replay[0];
    o_s3_fail = s3_resp_verify_fail[0];
    o_s3_misp = s3_resp_utag_misp[0];
    o_s3_wbf  = s3_resp_wb_fwd[0];
    o_s3_tlbc = s3_resp_tlb_cancel[0];
    @(posedge clk);

    // Cycle 4: registered wb_fwd_q sideband (WB hit or fr_word fill forward)
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid = asid;
    #1;
    o_wbf_v    = wb_fwd_valid[0];
    o_wbf_data = wb_fwd_data[0];
    @(posedge clk);
  endtask

  task automatic wait_fill(input int max_cyc);
    int c;
    for (c = 0; c < max_cyc; c++) begin
      @(negedge clk);
      if (mshr_fill) begin
        @(posedge clk);
        return;
      end
      @(posedge clk);
    end
    $fatal(1, "TIMEOUT waiting for mshr_fill");
  endtask

  task automatic do_store0(
    input logic [38:0]        va,
    input logic [PA_BITS-1:0] pa,
    input logic [15:0]        asid,
    input logic [63:0]        dw0
  );
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid = asid;
    st_req_valid[0]  = 1'b1;
    st_req_addr[0]   = {pa[PA_BITS-1:6], 6'd0};
    st_req_vcolor[0] = va[13:12];
    st_req_utag[0]   = dcache_utag_hash10(va[38:14], asid);
    st_req_utag_v[0] = 1'b1;
    st_req_data[0]   = {448'd0, dw0};
    st_req_strb[0]   = 64'h0000_0000_0000_00FF;
    st_req_id[0]     = 32'd1;
    @(posedge clk);
    @(negedge clk);
    clear_inputs();
    dtlb2dc_eff_asid = asid;
    @(posedge clk);
  endtask

  task automatic idle_cycles(input int n);
    for (int i = 0; i < n; i++) begin
      @(negedge clk);
      clear_inputs();
      @(posedge clk);
    end
  endtask

  logic        c2v, s3v, s3fail, s3misp, s3wbf, s3tlbc, wbfv;
  logic [1:0]  s3rep;
  logic [63:0] c2data, wbfdata;
  int          mshr_before;

  initial begin
    clear_inputs();
    dtlb2dc_eff_asid = 16'h0005;
    rst_n = 1'b0;
    // Sweep reset for all 256 sets so u_tag_sram & u_utag_sram initialize cleanly
    for (int i = 0; i < (1 << SRAM_SWEEP_AW) + 4; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    rst_n = 1'b1;
    idle_cycles(4);

    // =========================================================================
    // T1: Basic Refill + 3-cycle Track-1 fast utag hit + C3 Track-2 PA verify
    // =========================================================================
    begin
      logic [38:0]        va1 = 39'h00_0000_1040;
      logic [PA_BITS-1:0] pa1 = 36'h0_8000_0040;
      logic [63:0]        exp1 = {32'(pa1[35:6]), 24'hA1_BEEF, 8'd0};
      do_load0(va1, pa1, 1'b0, 1'b1, 1'b0, 16'h0005, 32'h11,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (c2v || !s3v || !s3fail || (s3rep != REPLAY_MSHR_HIT))
        $fatal(1, "T1 miss expected !c2v + C3 MSHR_HIT, got c2v=%0d s3v=%0d fail=%0d rep=%0d", c2v, s3v, s3fail, s3rep);
      wait_fill(20);
      idle_cycles(2);
      do_load0(va1, pa1, 1'b0, 1'b1, 1'b0, 16'h0005, 32'h12,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (s3rep != REPLAY_HIT) || (c2data !== exp1))
        $fatal(1, "T1 fast hit FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h exp=%h",
               c2v, s3v, s3fail, s3misp, c2data, exp1);
      $display("[PASS] T1: Basic Refill + 3-cycle Track-1 fast hit + C3 pure-FF verify");
    end

    // =========================================================================
    // T2: 15-bit Hash Collision + utag_install_unique + C3 late-verify catch + 1RW repair
    // =========================================================================
    begin
      // Same set (VA[13:6] == 8'h11), IDENTICAL 15-bit utag (flip bit 14 and bit 29!)
      logic [38:0]        va_a  = 39'h00_0000_0440;
      logic [38:0]        va_b  = 39'h00_2000_4440;
      logic [PA_BITS-1:0] pa_a  = 36'h0_8001_0440;
      logic [PA_BITS-1:0] pa_b  = 36'h0_8002_0440;
      logic [63:0]        exp_a = {32'(pa_a[35:6]), 24'hA1_BEEF, 8'd0};
      logic [63:0]        exp_b = {32'(pa_b[35:6]), 24'hA1_BEEF, 8'd0};
      if (dcache_utag_hash(va_a[38:14], 16'h5) !== dcache_utag_hash(va_b[38:14], 16'h5))
        $fatal(1, "T2 setup error: 15-bit utags must collide!");

      // Fill pa_a then pa_b (pa_b fill must atomically invalidate pa_a's duplicate utag!)
      do_load0(va_a, pa_a, 1'b0, 1'b1, 1'b0, 16'h5, 32'h21,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      wait_fill(20);
      idle_cycles(2);
      do_load0(va_b, pa_b, 1'b0, 1'b1, 1'b0, 16'h5, 32'h22,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      wait_fill(20);
      idle_cycles(2);

      // Load pa_b: hits fast in C2 and verifies clean in C3
      do_load0(va_b, pa_b, 1'b0, 1'b1, 1'b0, 16'h5, 32'h23,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== exp_b))
        $fatal(1, "T2 pa_b hit FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h exp=%h",
               c2v, s3v, s3fail, s3misp, c2data, exp_b);

      // Load pa_a (same 15b utag as pa_b!): C2 speculatively fires fast_hit, C3 MUST catch verify_fail + utag_misp!
      do_load0(va_a, pa_a, 1'b0, 1'b1, 1'b0, 16'h5, 32'h24,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || !s3fail || !s3misp || (s3rep != REPLAY_CONFLICT))
        $fatal(1, "T2 pa_a collision catch FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d rep=%0d",
               c2v, s3v, s3fail, s3misp, s3rep);
      idle_cycles(3); // let utag_rep_fire execute 1RW repair

      // Reload pa_a after 1RW repair: MUST now hit fast in C2 + verify clean in C3 with exact pa_a data!
      do_load0(va_a, pa_a, 1'b0, 1'b1, 1'b0, 16'h5, 32'h25,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== exp_a))
        $fatal(1, "T2 pa_a post-repair hit FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h exp=%h",
               c2v, s3v, s3fail, s3misp, c2data, exp_a);
      $display("[PASS] T2: 15-bit hash collision + utag_install_unique + C3 catch + 1RW repair");
    end

    // =========================================================================
    // T3: Dual-VA same-PA aliasing + utag_byp (anti-ping-pong zero livelock)
    // =========================================================================
    begin
      logic [38:0]        va1  = 39'h00_0000_0880;
      logic [38:0]        va2  = 39'h00_0000_4880; // same color VA[13:12]=0, different 15b utag!
      logic [PA_BITS-1:0] pa3  = 36'h0_8003_0880;
      logic [63:0]        exp3 = {32'(pa3[35:6]), 24'hA1_BEEF, 8'd0};
      do_load0(va1, pa3, 1'b0, 1'b1, 1'b0, 16'h5, 32'h31,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      wait_fill(20);
      idle_cycles(2);

      // Load via alias va2 (different utag) -> C2 early cancel (!c2v) + C3 utag_misp + 1RW repair to va2's utag
      do_load0(va2, pa3, 1'b0, 1'b1, 1'b0, 16'h5, 32'h32,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (c2v || !s3v || !s3fail || !s3misp || (s3rep != REPLAY_CONFLICT))
        $fatal(1, "T3 alias va2 expected !c2v + C3 misp, got c2v=%0d s3v=%0d fail=%0d misp=%0d rep=%0d",
               c2v, s3v, s3fail, s3misp, s3rep);
      idle_cycles(3);

      // Load via va1 with pa_known=1, utag_byp=1 (anti-ping-pong retry): MUST hit immediately even though utag=va2!
      do_load0(va1, pa3, 1'b1, 1'b1, 1'b1, 16'h5, 32'h33,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== exp3))
        $fatal(1, "T3 anti-ping-pong utag_byp FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h exp=%h",
               c2v, s3v, s3fail, s3misp, c2data, exp3);
      $display("[PASS] T3: Dual-VA same-PA aliasing + utag_byp anti-ping-pong");
    end

    // =========================================================================
    // T4: dcache_wb Cycle-3 wb_fwd -> Cycle-4 wb_fwd_q sideband + SWB bypass
    // =========================================================================
    begin
      logic [38:0]        va_base = 39'h00_0000_0C00; // set 0x30
      logic [PA_BITS-1:0] pa_w [5];
      logic [63:0]        dirty_val = 64'hDEAD_BEEF_CAFE_1234;
      for (int i = 0; i < 5; i++) pa_w[i] = 36'h0_8010_0C00 + (PA_BITS'(i) << 14);

      // Fill way 0..3 into set 0x30
      for (int i = 0; i < 4; i++) begin
        do_load0(va_base + (39'(i) << 14), pa_w[i], 1'b0, 1'b1, 1'b0, 16'h5, 32'h40 + i,
                 c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
        wait_fill(20);
        idle_cycles(2);
      end
      // Dirty way 0 via store (also tests SWB same-cycle hit immediately after store!)
      do_store0(va_base, pa_w[0], 16'h5, dirty_val);
      do_load0(va_base, pa_w[0], 1'b0, 1'b1, 1'b0, 16'h5, 32'h45,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== dirty_val))
        $fatal(1, "T4 SWB bypass hit FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h exp=%h",
               c2v, s3v, s3fail, s3misp, c2data, dirty_val);
      // Dirty all 4 ways so any PLRU victim evicted by 5th fill goes to dcache_wb!
      for (int i = 0; i < 4; i++) begin
        do_store0(va_base + (39'(i) << 14), pa_w[i], 16'h5, dirty_val ^ 64'(i));
        idle_cycles(2);
      end
      idle_cycles(8); // let SWB drain into data array

      // Stall WB AXI drain so the evicted dirty line sits in dcache_wb!
      hold_wb = 1'b1;
      do_load0(va_base + (39'd4 << 14), pa_w[4], 1'b0, 1'b1, 1'b0, 16'h5, 32'h46,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      wait_fill(20);
      idle_cycles(2);

      // Find which way 0..3 is currently in dcache_wb and load it!
      begin
        int vic = -1;
        for (int i = 0; i < 4; i++) begin
          for (int e = 0; e < WB_N; e++) begin
            if (wb_valid_mask[e] && (wb_line_addr[e] == pa_w[i][PA_BITS-1:6])) vic = i;
          end
        end
        if (vic < 0) $fatal(1, "T4 setup FAIL: no evicted dirty line found in dcache_wb");
        do_load0(va_base + (39'(vic) << 14), pa_w[vic], 1'b0, 1'b1, 1'b0, 16'h5, 32'h47,
                 c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
        if (c2v) $fatal(1, "T4 WB hit MUST NOT return on 3c Track-1 fast path!");
        if (!s3v || !s3fail || !s3wbf)
          $fatal(1, "T4 C3 wb_fwd FAIL: s3v=%0d fail=%0d wbf=%0d", s3v, s3fail, s3wbf);
        if (!wbfv || (wbfdata !== (dirty_val ^ 64'(vic))))
          $fatal(1, "T4 C4 wb_fwd_q sideband FAIL: wbfv=%0d data=%h exp=%h", wbfv, wbfdata, dirty_val ^ 64'(vic));
        $display("[PASS] T4: dcache_wb C3 wb_fwd -> C4 wb_fwd_q sideband + SWB same-cycle bypass");
      end
      hold_wb = 1'b0;
      idle_cycles(6);
    end

    // =========================================================================
    // T5: ASID switch + !dtlb2dc_ok C3 tlb_cancel (zero side-effect) + VIPT SYN_EVICT_S2
    // =========================================================================
    begin
      logic [38:0]        va5  = 39'h00_0000_1040; // already cached from T1 under asid=5
      logic [PA_BITS-1:0] pa5  = 36'h0_8000_0040;
      logic [63:0]        exp5 = {32'(pa5[35:6]), 24'hA1_BEEF, 8'd0};

      // Switch ASID 5 -> 6: utag changes -> C2 early cancel + C3 misp + repair -> fast hit under asid=6
      do_load0(va5, pa5, 1'b0, 1'b1, 1'b0, 16'h0006, 32'h51,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (c2v || !s3v || !s3fail || !s3misp || (s3rep != REPLAY_CONFLICT))
        $fatal(1, "T5 ASID switch expected !c2v + C3 misp, got c2v=%0d s3v=%0d fail=%0d misp=%0d rep=%0d",
               c2v, s3v, s3fail, s3misp, s3rep);
      idle_cycles(3);
      do_load0(va5, pa5, 1'b0, 1'b1, 1'b0, 16'h0006, 32'h52,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== exp5))
        $fatal(1, "T5 post-ASID-repair hit FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h",
               c2v, s3v, s3fail, s3misp, c2data);

      // !dtlb2dc_ok (DTLB miss/fault/MMIO): C3 MUST emit verify_fail=1, tlb_cancel=1, zero wb_fwd, zero MSHR alloc!
      mshr_before = mshr_alloc_cnt;
      do_load0(39'h00_0000_2500, 36'h0_8055_2500, 1'b0, 1'b0, 1'b0, 16'h0006, 32'h53,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      idle_cycles(3);
      if (c2v || !s3v || !s3fail || !s3tlbc || wbfv || (mshr_alloc_cnt != mshr_before))
        $fatal(1, "T5 !dtlb2dc_ok side-effect FAIL: c2v=%0d s3v=%0d fail=%0d tlbc=%0d wbfv=%0d mshr_delta=%0d",
               c2v, s3v, s3fail, s3tlbc, wbfv, mshr_alloc_cnt - mshr_before);

      // Also test DTLB-miss-with-utag-hit (va5 IS cached under asid=6, but dtlb2dc_ok=0!):
      // C2 fires fast_hit speculatively, C3 MUST catch verify_fail=1 + tlb_cancel=1 with zero side effects!
      do_load0(va5, pa5, 1'b0, 1'b0, 1'b0, 16'h0006, 32'h56,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || !s3fail || !s3tlbc || wbfv)
        $fatal(1, "T5 DTLB-miss-with-utag-hit FAIL: c2v=%0d s3v=%0d fail=%0d tlbc=%0d wbfv=%0d",
               c2v, s3v, s3fail, s3tlbc, wbfv);

      // VIPT synonym eviction: access same PA pa5 under a DIFFERENT VA color (VA[13:12]=2 vs 1)!
      // Dirty pa5 first under color 1, then access under color 2 -> SYN_EVICT_S2 evicts color 1 & refills color 2!
      do_store0(va5, pa5, 16'h0006, 64'h1122_3344_5566_7788);
      idle_cycles(6);
      do_load0(39'h00_0000_2040, pa5, 1'b0, 1'b1, 1'b0, 16'h0006, 32'h54,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      wait_fill(30);
      idle_cycles(4);
      do_load0(39'h00_0000_2040, pa5, 1'b0, 1'b1, 1'b0, 16'h0006, 32'h55,
               c2v, c2data, s3v, s3rep, s3fail, s3misp, s3wbf, s3tlbc, wbfv, wbfdata);
      if (!c2v || !s3v || s3fail || s3misp || (c2data !== 64'h1122_3344_5566_7788))
        $fatal(1, "T5 VIPT SYN_EVICT_S2 FAIL: c2v=%0d s3v=%0d fail=%0d misp=%0d data=%h",
               c2v, s3v, s3fail, s3misp, c2data);
      $display("[PASS] T5: ASID switch + !dtlb2dc_ok C3 tlb_cancel (incl. utag-hit) + VIPT SYN_EVICT_S2");
    end

    $display("ALL A1_UTAG_EQ TESTS PASSED (5/5)");
    $finish;
  end

endmodule
`default_nettype wire
