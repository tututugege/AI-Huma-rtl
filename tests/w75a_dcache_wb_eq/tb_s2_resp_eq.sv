`default_nettype none
// Equivalence test: refactored dcache_s2_ld + dcache_resp (unified 5:1 sliced load data mux + zero-gate resp data pass)
// vs golden behavioral reference of the original separate dcache_s2_ld + dcache_resp fill-forward logic (100k cycles).
module tb_s2_resp_eq;
  import dcache_pkg::*;
  import memcpu_pkg::REPLAY_HIT, memcpu_pkg::REPLAY_CONFLICT, memcpu_pkg::REPLAY_MSHR_HIT, memcpu_pkg::REPLAY_MSHR_FULL;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  // Inputs to dcache_s2_ld + dcache_resp
  logic [NLD-1:0]       slot_valid, slot_tlb_ok, slot_replayed, slot_pf, slot_perf_replay, slot_lsu;
  logic [WAYS-1:0]      rd_pf [NLD];
  logic                 s2f_valid, fr_valid, fr_dirty, fill_valid, rel_event;
  logic [LINE_W-1:0]    s2f_line, fr_line, fill_line;
  logic [LINE_BITS-1:0] fr_data;
  logic [31:0]          slot_addr_ld [NLD];
  logic [31:0]          slot_addr_all [NSLOT];
  logic [31:0]          ld_id [NLD];
  logic [NLD-1:0]       retry_issue;
  logic [2:0]           icache_req_s2;
  logic [WAYS-1:0]      rd_valid [NLD];
  logic [NLD*WAYS*TAG_W-1:0] rd_tag;
  logic [NLD*WAYS*DW-1:0]    rd_data;
  logic [DW-1:0]        swb_byp_data [NLD][WAYS];
  logic [SBW-1:0]       swb_byp_strb [NLD][WAYS];
  logic [NLD-1:0]       byp_valid;
  logic [DW-1:0]        byp_data [NLD];
  logic [NLD-1:0]       find_hit;
  logic [CNT_W-1:0]     free_in;
  logic [NST-1:0]       st_valid;
  logic [1:0]           st_replay [NST];
  logic [31:0]          st_id [NST];

  // DUT wires
  logic [NLD-1:0]       s2ld_valid, s2ld_retry, s2ld_bconf;
  logic [DW-1:0]        s2ld_data [NLD];
  logic [1:0]           s2ld_replay [NLD];
  logic [NLD-1:0]       dut_mreq_en, dut_lu_en, dut_cand_out, dut_byp_and_hit;
  logic [1:0]           dut_lu_way [NLD];
  logic [WAYS-1:0]      dut_lu_way_oh [NLD];
  logic [NLD-1:0]       dut_pf_cand, dut_acc_valid, dut_acc_miss, dut_acc_pf_hit, dut_pfc_en;
  logic [LINE_W-1:0]    dut_acc_line [NLD];

  logic                 dut_frf_dirty, dut_pub_fill;
  logic [LINE_BITS-1:0] dut_frf_data;
  logic [NSLOT-1:0]     dut_pend_valid;
  logic [NLD-1:0]       dut_pub_ld_valid, dut_pub_ld_retry, dut_pub_ld_bconf;
  logic [DW-1:0]        dut_pub_ld_data [NLD];
  logic [31:0]          dut_pub_ld_id [NLD];
  logic [1:0]           dut_pub_ld_replay [NLD];
  logic [NST-1:0]       dut_pub_st_valid;
  logic [1:0]           dut_pub_st_replay [NST];
  logic [31:0]          dut_pub_st_id [NST];
  logic [LINE_W-1:0]    dut_pub_fill_line;

  for (genvar i = 0; i < NLD; i++) begin : g_sa
    assign slot_addr_all[i] = slot_addr_ld[i];
  end
  for (genvar i = 0; i < NST; i++) begin : g_st
    assign slot_addr_all[NLD+i] = 32'h0;
  end

  dcache_s2_ld u_ld (
    .slot_valid(slot_valid), .slot_tlb_ok(slot_tlb_ok), .slot_replayed(slot_replayed),
    .slot_pf(slot_pf), .slot_perf_replay(slot_perf_replay), .slot_lsu(slot_lsu),
    .rd_pf(rd_pf), .s2f_valid(s2f_valid), .s2f_line(s2f_line),
    .fr_valid(fr_valid), .fr_line(fr_line), .fr_data(fr_data),
    .slot_addr(slot_addr_ld), .retry_issue(retry_issue), .icache_req_s2(icache_req_s2),
    .rd_valid(rd_valid), .rd_tag(rd_tag), .rd_data(rd_data),
    .swb_byp_data(swb_byp_data), .swb_byp_strb(swb_byp_strb),
    .byp_valid(byp_valid), .byp_data(byp_data), .find_hit(find_hit), .free_in(free_in),
    .resp_valid(s2ld_valid), .resp_data(s2ld_data), .resp_retry(s2ld_retry), .resp_bconf(s2ld_bconf),
    .resp_replay(s2ld_replay), .mreq_en(dut_mreq_en), .lu_en(dut_lu_en),
    .lu_way(dut_lu_way), .lu_way_oh(dut_lu_way_oh), .cand_out(dut_cand_out),
    .byp_and_hit(dut_byp_and_hit), .pf_cand(dut_pf_cand), .acc_valid(dut_acc_valid),
    .acc_line(dut_acc_line), .acc_miss(dut_acc_miss), .acc_pf_hit(dut_acc_pf_hit), .dem_hit(), .pfc_en(dut_pfc_en)
  );

  dcache_resp u_resp (
    .clk(clk), .rst_n(rst_n),
    .ld_valid(s2ld_valid), .ld_data(s2ld_data), .ld_id(ld_id),
    .ld_retry(s2ld_retry), .ld_bconf(s2ld_bconf), .ld_replay(s2ld_replay),
    .st_valid(st_valid), .st_replay(st_replay), .st_id(st_id),
    .fill_valid(fill_valid), .rel_event(rel_event), .fill_line(fill_line),
    .slot_addr(slot_addr_all),
    .fr_valid(fr_valid), .fr_line(fr_line), .fr_dirty(fr_dirty), .fr_data(fr_data),
    .frf_dirty(dut_frf_dirty), .frf_data(dut_frf_data), .pend_valid(dut_pend_valid),
    .pub_ld_valid(dut_pub_ld_valid), .pub_ld_data(dut_pub_ld_data), .pub_ld_id(dut_pub_ld_id),
    .pub_ld_retry(dut_pub_ld_retry), .pub_ld_bconf(dut_pub_ld_bconf), .pub_ld_replay(dut_pub_ld_replay),
    .pub_st_valid(dut_pub_st_valid), .pub_st_replay(dut_pub_st_replay), .pub_st_id(dut_pub_st_id),
    .pub_fill(dut_pub_fill), .pub_fill_line(dut_pub_fill_line)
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

  int unsigned cov_wb_byp = 0;
  int unsigned cov_cache_hit = 0;
  int unsigned cov_fwd_hit = 0;
  int unsigned cov_fwd_full = 0;
  int unsigned cov_wb_and_hit = 0;
  int unsigned cov_wb_and_fr = 0;
  int unsigned cov_hit_and_fr = 0;
  int unsigned cov_wb_suppressed = 0;

  initial begin
    rng = 64'hDEADBEEF_87654321;
    rst_n = 1'b0;
    slot_valid = '0; slot_tlb_ok = '0; slot_replayed = '0; slot_pf = '0;
    slot_perf_replay = '0; slot_lsu = '0;
    s2f_valid = 1'b0; s2f_line = '0; fr_valid = 1'b0; fr_line = '0; fr_dirty = 1'b0; fr_data = '0;
    fill_valid = 1'b0; rel_event = 1'b0; fill_line = '0;
    icache_req_s2 = 3'd4; rd_tag = '0; rd_data = '0;
    byp_valid = '0; find_hit = '0; free_in = '0; retry_issue = '0; st_valid = '0;
    for (int i = 0; i < NLD; i++) begin
      slot_addr_ld[i] = '0; ld_id[i] = '0; rd_valid[i] = '0; rd_pf[i] = '0; byp_data[i] = '0;
      for (int w = 0; w < WAYS; w++) begin swb_byp_data[i][w] = '0; swb_byp_strb[i][w] = '0; end
    end
    for (int i = 0; i < NST; i++) begin st_replay[i] = REPLAY_HIT; st_id[i] = '0; end
    repeat (3) @(posedge clk);
    #1;
    rst_n = 1'b1;

    for (int cyc = 0; cyc < 100000; cyc++) begin
      logic [63:0] r;
      int used_mshr;
      r = next_rng();

      s2f_valid     = r[0];
      s2f_line      = {22'h12345, r[4:1]};
      fr_valid      = r[5];
      fr_line       = {22'h12345, r[9:6]};
      fr_dirty      = r[10];
      fill_valid    = r[11];
      rel_event     = r[12];
      fill_line     = {22'h12345, r[16:13]};
      icache_req_s2 = (r[19:17] < 3'd4) ? r[19:17] : 3'd4;
      free_in       = CNT_W'(r[22:20]); // 0..7 so MSHR_FULL happens often
      st_valid      = '0; // S2 store never has st_replay[1]==1 on fr_line

      for (int w = 0; w < DWORDS; w++) fr_data[w * DW +: DW] = next_rng();

      for (int i = 0; i < NLD; i++) begin
        logic [63:0] ri;
        logic [TAG_W-1:0] req_tag;
        int hit_way_sel;
        ri = next_rng();
        slot_valid[i]       = ri[0];
        slot_tlb_ok[i]      = ri[1] | ri[2]; // 75% ok
        slot_replayed[i]    = (ri[4:3] == 2'b00);
        slot_pf[i]          = (ri[7:5] == 3'b000);
        slot_perf_replay[i] = ri[8];
        slot_lsu[i]         = ri[9];
        retry_issue[i]      = ri[10];
        byp_valid[i]        = (ri[12:11] == 2'b00);
        find_hit[i]         = (ri[14:13] == 2'b00);
        ld_id[i]            = ri[46:15];
        byp_data[i]         = next_rng();

        // Pick address so frequent collisions with fr_line / s2f_line occur
        if (ri[15]) begin
          slot_addr_ld[i] = {fr_line, ri[18:16], ri[21:19]};
        end else begin
          slot_addr_ld[i] = {22'h12345, ri[25:22], ri[28:26], ri[31:29]};
        end
        req_tag = slot_addr_ld[i][31 -: TAG_W];

        // Generate 4 ways with strictly unique tags (legal cache set invariant: hit_in is $onehot0)
        hit_way_sel = (ri[34:32] < 3'd4) ? int'(ri[34:32]) : -1;
        for (int w = 0; w < WAYS; w++) begin
          logic [63:0] rw;
          rw = next_rng();
          rd_valid[i][w] = rw[0];
          rd_pf[i][w]    = rw[1];
          if (w == hit_way_sel) begin
            rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] = req_tag;
          end else begin
            // Guarantee distinct non-matching tag
            rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] = req_tag ^ TAG_W'(w + 1);
          end
          rd_data[(i * WAYS + w) * DW +: DW] = next_rng();
          swb_byp_data[i][w]                 = next_rng();
          swb_byp_strb[i][w]                 = rw[9:2];
        end
      end

      #1;

      // Golden reference calculation (exact original dcache_s2_ld + dcache_resp)
      used_mshr = 0;
      for (int i = 0; i < NLD; i++) begin
        logic            g_normal, g_wb_byp, g_probe, g_hit_any, g_fill_same, g_alloc_ok;
        logic            g_resp_valid, g_resp_retry, g_resp_bconf;
        logic [1:0]      g_resp_replay, g_pub_replay;
        logic [DW-1:0]   g_hit_data, g_resp_data, g_pub_data;
        int              g_hit_w;

        g_hit_any  = 1'b0;
        g_hit_w    = 0;
        g_hit_data = '0;
        for (int w = 0; w < WAYS; w++) begin
          if (rd_valid[i][w] && (rd_tag[(i * WAYS + w) * TAG_W +: TAG_W] == slot_addr_ld[i][31 -: TAG_W])) begin
            g_hit_any  = 1'b1;
            g_hit_w    = w;
            g_hit_data = rd_data[(i * WAYS + w) * DW +: DW];
            for (int b = 0; b < SBW; b++) begin
              if (swb_byp_strb[i][w][b]) g_hit_data[8*b +: 8] = swb_byp_data[i][w][8*b +: 8];
            end
          end
        end

        g_normal    = slot_valid[i] && slot_tlb_ok[i] && !slot_replayed[i] && !slot_pf[i];
        g_wb_byp    = byp_valid[i] && !find_hit[i];
        g_probe     = (icache_req_s2 == 3'(i));
        g_fill_same = (s2f_valid && s2f_line == slot_addr_ld[i][31:OFF_W]) ||
                      (fr_valid  && fr_line  == slot_addr_ld[i][31:OFF_W]);
        g_alloc_ok  = 1'b0;
        if (g_normal && !g_wb_byp && !g_hit_any && !g_probe && !find_hit[i]) begin
          if (used_mshr < int'(free_in)) g_alloc_ok = 1'b1;
          used_mshr++;
        end

        g_resp_valid  = slot_valid[i] && slot_tlb_ok[i] && !slot_pf[i] && !(slot_replayed[i] && retry_issue[i]);
        g_resp_retry  = slot_replayed[i];
        g_resp_bconf  = slot_replayed[i];
        g_resp_data   = '0;
        g_resp_replay = REPLAY_CONFLICT;
        if (g_normal) begin
          g_resp_retry = 1'b0;
          g_resp_bconf = 1'b0;
          if (g_wb_byp) begin
            g_resp_data   = byp_data[i];
            g_resp_replay = REPLAY_HIT;
            cov_wb_byp++;
            if (g_hit_any) cov_wb_and_hit++;
            if (fr_valid && (slot_addr_ld[i][31:OFF_W] == fr_line)) cov_wb_and_fr++;
          end else if (g_hit_any) begin
            g_resp_data   = g_hit_data;
            g_resp_replay = REPLAY_HIT;
            cov_cache_hit++;
            if (fr_valid && (slot_addr_ld[i][31:OFF_W] == fr_line)) cov_hit_and_fr++;
          end else if (g_probe) begin
            g_resp_retry  = find_hit[i] || g_fill_same;
            g_resp_replay = REPLAY_CONFLICT;
          end else if (find_hit[i] || g_alloc_ok) begin
            g_resp_replay = REPLAY_MSHR_HIT;
          end else begin
            g_resp_replay = REPLAY_MSHR_FULL;
          end
          if (byp_valid[i] && find_hit[i]) cov_wb_suppressed++;
        end

        // Original dcache_resp fill-forwarding
        g_pub_data   = g_resp_data;
        g_pub_replay = g_resp_replay;
        if (g_resp_valid && fr_valid && g_resp_replay[1] && (slot_addr_ld[i][31:OFF_W] == fr_line)) begin
          g_pub_data   = line_word(fr_data, slot_addr_ld[i][SB_OFF +: WORD_W]);
          g_pub_replay = REPLAY_HIT;
          if (g_resp_replay == REPLAY_MSHR_HIT)  cov_fwd_hit++;
          if (g_resp_replay == REPLAY_MSHR_FULL) cov_fwd_full++;
        end

        if (dut_pub_ld_valid[i] !== g_resp_valid ||
            dut_pub_ld_retry[i] !== g_resp_retry ||
            dut_pub_ld_bconf[i] !== g_resp_bconf ||
            dut_pub_ld_replay[i] !== g_pub_replay ||
            dut_pub_ld_data[i] !== g_pub_data ||
            dut_mreq_en[i] !== g_alloc_ok) begin
          $fatal(1, "cyc=%0d port=%0d MISMATCH dut=(v=%0b rty=%0b bc=%0b rep=%0d data=%h mreq=%0b) ref=(v=%0b rty=%0b bc=%0b rep=%0d data=%h mreq=%0b)",
                 cyc, i,
                 dut_pub_ld_valid[i], dut_pub_ld_retry[i], dut_pub_ld_bconf[i], dut_pub_ld_replay[i], dut_pub_ld_data[i], dut_mreq_en[i],
                 g_resp_valid, g_resp_retry, g_resp_bconf, g_pub_replay, g_pub_data, g_alloc_ok);
        end
        if (g_normal && !g_wb_byp && g_hit_any && (dut_lu_way[i] !== 2'(g_hit_w))) begin
          $fatal(1, "cyc=%0d port=%0d MISMATCH lu_way dut=%0d ref=%0d", cyc, i, dut_lu_way[i], g_hit_w);
        end
      end

      @(posedge clk);
      #1;
    end

    if (cov_wb_byp < 1000 || cov_cache_hit < 1000 || cov_fwd_hit < 1000 || cov_fwd_full < 500 ||
        cov_wb_and_hit < 500 || cov_wb_and_fr < 500 || cov_hit_and_fr < 500 || cov_wb_suppressed < 500) begin
      $fatal(1, "INSUFFICIENT COVERAGE wb=%0d hit=%0d fwd_h=%0d fwd_f=%0d wb_hit=%0d wb_fr=%0d hit_fr=%0d wb_sup=%0d",
             cov_wb_byp, cov_cache_hit, cov_fwd_hit, cov_fwd_full,
             cov_wb_and_hit, cov_wb_and_fr, cov_hit_and_fr, cov_wb_suppressed);
    end
    $display("PASS tb_s2_resp_eq: 100000 cyc | wb=%0d hit=%0d fwd_hit=%0d fwd_full=%0d wb_and_hit=%0d wb_and_fr=%0d hit_and_fr=%0d wb_sup=%0d",
             cov_wb_byp, cov_cache_hit, cov_fwd_hit, cov_fwd_full,
             cov_wb_and_hit, cov_wb_and_fr, cov_hit_and_fr, cov_wb_suppressed);
    $finish;
  end
endmodule
`default_nettype wire
