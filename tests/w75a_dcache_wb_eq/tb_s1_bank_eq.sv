`default_nettype none
// Equivalence test: refactored dcache_s1 (grant-decoupled s1_rd_bank_busy + !fr_valid Stage-P1 port_free[0])
// vs golden reference formulas over 100,000 random cycles (covering P3 probe, retries, SWB preempt, pf, SYN/fill).
module tb_s1_bank_eq;
  import dcache_pkg::*;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [NLD-1:0]       ld_req_valid, ld_req_tlb_ok;
  logic [31:0]          ld_req_addr [NLD], ld_req_id [NLD], ld_req_pc [NLD];
  logic                 ld_req_replay [NLD];
  logic [38:0]          ld_req_va [NLD];
  logic [NST-1:0]       st_req_valid;
  logic [31:0]          st_req_addr [NST], st_req_id [NST];
  logic [1:0]           st_req_vcolor [NST];
  logic [LINE_BITS-1:0] st_req_data [NST];
  logic [LINE_BYTES-1:0] st_req_strb [NST];
  logic [2:0]           icache_req;
  logic                 pf_head_valid, pf_head_llc, pf_taken;
  logic [LINE_W-1:0]    pf_head_line;
  logic [1:0]           pf_head_vcolor;
  logic [NSLOT-1:0]     blocked;
  logic                 fr_valid, fr_dirty, fr_pf;
  logic [LINE_W-1:0]    fr_line;
  logic [MSHR_IDW-1:0]  fr_id;
  logic [1:0]           fr_vcolor;
  logic [LINE_BITS-1:0] fr_data;
  logic [MSHR_N-1:0]    mshr_valid_mask, mshr_probe_need_mask, p2_clear_inflight;
  logic [LINE_W-1:0]    mshr_line_addr [MSHR_N];
  logic [1:0]           mshr_vcolor [MSHR_N];
  logic [SETS-1:0]      set_any_valid;
  logic                 s2_fill_valid;
  syn_evict_t           syn_after_s2;
  logic [WBANKS-1:0]    swb_preempt_mask;
  logic                 st_swb_full;
  logic [NST-1:0]       mrg_en;
  logic [LINE_BITS-1:0] mrg_data [NST];
  logic [LINE_BYTES-1:0] mrg_strb [NST];

  // DUT outputs
  logic [NSLOT-1:0]     slot_valid, slot_replayed, retry_issue, retry_busy, s1_rd_en;
  logic [NLD-1:0]       slot_tlb_ok, slot_pf, slot_pf_llc, slot_perf_replay, s1_ld_data_re;
  logic [31:0]          slot_addr [NSLOT], slot_id [NSLOT], slot_pc [NLD];
  logic [38:0]          slot_va [NLD];
  logic [1:0]           slot_st_vcolor [NST], s2f_vcolor;
  logic [LINE_BITS-1:0] slot_data [NST], s2f_data;
  logic [LINE_BYTES-1:0] slot_strb [NST];
  logic [2:0]           icache_req_s2;
  logic                 s2f_valid, s2f_dirty, s2f_pf, same_fill, s1_fs_en;
  logic [MSHR_IDW-1:0]  s2f_id;
  logic [LINE_W-1:0]    s2f_line;
  probe_p2_t            probe_p2;
  syn_evict_t           probe_syn;
  logic [SET_W-1:0]     s1_rd_set [NSLOT], s1_fs_set, probe_rd_set [PROBE_PORTS];
  logic [WBANK_W-1:0]   s1_rd_wbank [NLD];
  logic [PROBE_PORTS-1:0] probe_rd_en;
  logic                 syn_blocks_banks_o, fill_occupies_bank_o;
  logic [WBANKS-1:0]    s1_rd_bank_busy;

  dcache_s1 dut (
    .clk(clk), .rst_n(rst_n),
    .ld_req_valid(ld_req_valid), .ld_req_tlb_ok(ld_req_tlb_ok), .ld_req_addr(ld_req_addr),
    .ld_req_id(ld_req_id), .ld_req_replay(ld_req_replay), .ld_req_pc(ld_req_pc), .ld_req_va(ld_req_va),
    .st_req_valid(st_req_valid), .st_req_addr(st_req_addr), .st_req_vcolor(st_req_vcolor),
    .st_req_data(st_req_data), .st_req_strb(st_req_strb), .st_req_id(st_req_id),
    .icache_req(icache_req),
    .pf_head_valid(pf_head_valid), .pf_head_line(pf_head_line), .pf_head_llc(pf_head_llc),
    .pf_head_vcolor(pf_head_vcolor), .pf_taken(pf_taken),
    .blocked(blocked),
    .fr_valid(fr_valid), .fr_line(fr_line), .fr_id(fr_id), .fr_dirty(fr_dirty),
    .fr_pf(fr_pf), .fr_vcolor(fr_vcolor), .fr_data(fr_data),
    .mshr_valid_mask(mshr_valid_mask), .mshr_probe_need_mask(mshr_probe_need_mask),
    .mshr_line_addr(mshr_line_addr), .mshr_vcolor(mshr_vcolor),
    .set_any_valid(set_any_valid),
    .s2_fill_valid(s2_fill_valid), .syn_after_s2(syn_after_s2), .p2_clear_inflight(p2_clear_inflight),
    .swb_preempt_mask(swb_preempt_mask), .st_swb_full(st_swb_full),
    .mrg_en(mrg_en), .mrg_data(mrg_data), .mrg_strb(mrg_strb),
    .slot_valid(slot_valid), .slot_tlb_ok(slot_tlb_ok), .slot_replayed(slot_replayed),
    .slot_addr(slot_addr), .slot_id(slot_id), .slot_st_vcolor(slot_st_vcolor),
    .slot_data(slot_data), .slot_strb(slot_strb), .icache_req_s2(icache_req_s2),
    .slot_pf(slot_pf), .slot_pf_llc(slot_pf_llc), .slot_pc(slot_pc), .slot_va(slot_va),
    .slot_perf_replay(slot_perf_replay), .retry_issue(retry_issue), .retry_busy(retry_busy),
    .s2f_valid(s2f_valid), .s2f_id(s2f_id), .s2f_dirty(s2f_dirty), .s2f_pf(s2f_pf),
    .s2f_vcolor(s2f_vcolor), .s2f_line(s2f_line), .s2f_data(s2f_data), .same_fill(same_fill),
    .probe_p2(probe_p2), .probe_syn(probe_syn),
    .s1_rd_en(s1_rd_en), .s1_rd_set(s1_rd_set), .s1_ld_data_re(s1_ld_data_re), .s1_rd_wbank(s1_rd_wbank),
    .s1_fs_en(s1_fs_en), .s1_fs_set(s1_fs_set), .probe_rd_en(probe_rd_en), .probe_rd_set(probe_rd_set),
    .syn_blocks_banks_o(syn_blocks_banks_o), .fill_occupies_bank_o(fill_occupies_bank_o),
    .s1_rd_bank_busy(s1_rd_bank_busy)
  );

  logic [63:0] rng;
  function automatic logic [63:0] next_rng();
    logic [63:0] x;
    x = rng;
    x = x ^ (x >> 12);
    x = x ^ (x << 25);
    x = x ^ (x >> 27);
    rng = x;
    return x * 64'h2545F4914F6CDD1D;
  endfunction

  int unsigned cov_preempt = 0;
  int unsigned cov_pf_taken = 0;
  int unsigned cov_bank_coll = 0;
  int unsigned cov_probe_launch = 0;
  int unsigned cov_syn_s2 = 0;

  initial begin
    rng = 64'h1357_9BDF_2468_ACE0;
    rst_n = 1'b0;
    ld_req_valid = '0; ld_req_tlb_ok = '1; st_req_valid = '0;
    icache_req = 3'd4; pf_head_valid = 1'b0; pf_head_line = '0; pf_head_llc = 1'b0; pf_head_vcolor = '0;
    blocked = '0; fr_valid = 1'b0; fr_line = '0; fr_id = '0; fr_dirty = 1'b0; fr_pf = 1'b0; fr_vcolor = '0; fr_data = '0;
    mshr_valid_mask = '0; mshr_probe_need_mask = '0; p2_clear_inflight = '0;
    set_any_valid = '1; s2_fill_valid = 1'b0; syn_after_s2 = '0;
    swb_preempt_mask = '0; st_swb_full = 1'b0; mrg_en = '0;
    for (int i = 0; i < NLD; i++) begin
      ld_req_addr[i] = '0; ld_req_id[i] = '0; ld_req_pc[i] = '0; ld_req_va[i] = '0; ld_req_replay[i] = 1'b0;
    end
    for (int i = 0; i < NST; i++) begin
      st_req_addr[i] = '0; st_req_id[i] = '0; st_req_vcolor[i] = '0; st_req_data[i] = '0; st_req_strb[i] = '0;
      mrg_data[i] = '0; mrg_strb[i] = '0;
    end
    for (int e = 0; e < MSHR_N; e++) begin mshr_line_addr[e] = '0; mshr_vcolor[e] = '0; end
    repeat (3) @(posedge clk);
    #1;
    rst_n = 1'b1;

    for (int cyc = 0; cyc < 100000; cyc++) begin
      logic [63:0] r0, r1;
      logic [WBANKS-1:0] ref_busy;
      int n_ld_en;
      r0 = next_rng();
      r1 = next_rng();

      ld_req_valid     = r0[3:0];
      ld_req_tlb_ok    = r0[7:4] | r0[11:8];
      st_req_valid     = r0[12 +: NST];
      icache_req       = (r0[15:13] < 3'd4) ? r0[15:13] : 3'd4;
      pf_head_valid    = r0[16];
      pf_head_line     = r0[42:17];
      pf_head_llc      = r0[43];
      pf_head_vcolor   = r0[45:44];
      blocked          = r0[50:46] & {NSLOT{r0[51]}};
      fr_valid         = (r0[54:52] == 3'b000);
      fr_line          = r1[25:0];
      fr_id            = r1[29:26];
      fr_vcolor        = r1[31:30];
      fr_dirty         = r1[32];
      fr_pf            = r1[33];
      swb_preempt_mask = r1[34] ? r1[42:35] : '0;
      st_swb_full      = r1[43];

      // Legal s2_fill_valid: ONLY possible when s2f_valid == 1 (dcache_s2_fill invariant)
      s2_fill_valid = s2f_valid && r1[44];
      // Legal mrg_en: never fires when !s2f_valid_d; keep 0 to focus on bank/probe paths cleanly
      mrg_en = '0;

      // Legal probe / SYN_EVICT stimulus
      mshr_valid_mask      = r1[60:45];
      mshr_probe_need_mask = mshr_valid_mask & next_rng()[15:0];
      p2_clear_inflight    = probe_p2.valid ? (MSHR_N'(1) << probe_p2.mshr_id) : '0;
      for (int e = 0; e < MSHR_N; e++) begin
        mshr_line_addr[e] = {20'h55aa0, 6'(e)};
        mshr_vcolor[e]    = 2'(e);
      end
      syn_after_s2 = '0;
      if (probe_syn.state == SYN_IDLE && probe_p2.valid && !probe_p2.skip_sram && (r1[63:61] == 3'b000) &&
          mshr_valid_mask[probe_p2.mshr_id]) begin
        syn_after_s2 = '{state: SYN_EVICT_S1, mshr_id: probe_p2.mshr_id, pa_line: probe_p2.pa_line,
                         syn_set: {2'b01, probe_p2.pa_line[PAGE_SET_W-1:0]}, syn_way: 2'd1};
      end else if (probe_syn.state == SYN_EVICT_S2) begin
        cov_syn_s2++;
        syn_after_s2 = r1[63] ? '0 : probe_syn;
      end

      for (int i = 0; i < NLD; i++) begin
        logic [63:0] rl;
        rl = next_rng();
        ld_req_va[i]     = {25'd0, rl[13:0]};
        ld_req_addr[i]   = {rl[31:6], rl[5:0]};
        ld_req_id[i]     = {rl[32], 31'(cyc + i)};
        ld_req_pc[i]     = rl[63:32];
        ld_req_replay[i] = rl[14];
      end
      for (int i = 0; i < NST; i++) begin
        logic [63:0] rs;
        rs = next_rng();
        st_req_addr[i]   = {rs[31:6], 6'd0};
        st_req_vcolor[i] = rs[1:0];
        st_req_id[i]     = {rs[2], 31'(cyc)};
      end

      #1;

      // Golden check 1: s1_rd_bank_busy must equal fill_occupies_bank | (pf_taken on bank 0) | granted load banks
      ref_busy = '0;
      n_ld_en  = 0;
      for (int b = 0; b < WBANKS; b++) begin
        ref_busy[b] = fill_occupies_bank_o || (pf_taken && (b == 0));
        for (int j = 0; j < NLD; j++) begin
          if (s1_ld_data_re[j] && (s1_rd_wbank[j] == WBANK_W'(b))) ref_busy[b] = 1'b1;
        end
      end
      if (s1_rd_bank_busy !== ref_busy) begin
        $fatal(1, "cyc=%0d MISMATCH s1_rd_bank_busy dut=%b ref=%b fill=%0b preempt=%b pf=%0b ld_re=%b",
               cyc, s1_rd_bank_busy, ref_busy, fill_occupies_bank_o, swb_preempt_mask, pf_taken, s1_ld_data_re);
      end

      // Golden check 2: whenever !s2f_valid && probe_syn.state == SYN_IDLE, s1_fs_en MUST equal fr_valid
      // AND probe_rd_en[0] MUST NOT collide with s1_fs_en!
      if (!s2f_valid && (probe_syn.state == SYN_IDLE)) begin
        if (s1_fs_en !== fr_valid) begin
          $fatal(1, "cyc=%0d MISMATCH s1_fs_en=%0b != fr_valid=%0b under !s2f_valid && SYN_IDLE",
                 cyc, s1_fs_en, fr_valid);
        end
      end
      if (probe_rd_en[0] && s1_fs_en) begin
        $fatal(1, "cyc=%0d COLLISION probe_rd_en[0] && s1_fs_en!", cyc);
      end
      if (probe_rd_en[1] && s1_rd_en[NLD]) begin
        $fatal(1, "cyc=%0d COLLISION probe_rd_en[1] && s1_rd_en[NLD]!", cyc);
      end

      if (|swb_preempt_mask && !fill_occupies_bank_o) cov_preempt++;
      if (pf_taken) cov_pf_taken++;
      for (int j = 0; j < NLD; j++) if (s1_ld_data_re[j]) n_ld_en++;
      if (n_ld_en >= 2 && (|slot_replayed[NLD-1:0])) cov_bank_coll++;
      if (|probe_rd_en) cov_probe_launch++;

      @(posedge clk);
      #1;
    end

    if (cov_preempt < 1000 || cov_pf_taken < 1000 || cov_bank_coll < 1000 || cov_probe_launch < 1000) begin
      $fatal(1, "INSUFFICIENT COVERAGE preempt=%0d pf=%0d coll=%0d probe=%0d syn_s2=%0d",
             cov_preempt, cov_pf_taken, cov_bank_coll, cov_probe_launch, cov_syn_s2);
    end
    $display("PASS tb_s1_bank_eq: 100000 cyc | preempt=%0d pf=%0d bank_coll=%0d probe_launch=%0d syn_s2=%0d",
             cov_preempt, cov_pf_taken, cov_bank_coll, cov_probe_launch, cov_syn_s2);
    $finish;
  end
endmodule
`default_nettype wire
