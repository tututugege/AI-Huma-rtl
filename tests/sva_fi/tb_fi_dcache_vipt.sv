`default_nettype none

module fi_tb
  import dcache_pkg::*;
(
  input logic clk,
  input logic rst_n
);
  int fault_id;
  initial begin
    fault_id = 0;
    void'($value$plusargs("FAULT=%d", fault_id));
  end

  int cyc;
  always_ff @(posedge clk) begin
    if (!rst_n) cyc <= 0;
    else        cyc <= cyc + 1;
  end

  logic [NSLOT-1:0]          slot_valid;
  logic [NLD-1:0]            slot_tlb_ok;
  logic [NSLOT-1:0]          slot_replayed;
  logic [31:0]               st_addr [NST];
  logic [WAYS-1:0]           ld_lu_way_oh [NLD];
  logic [WAYS-1:0]           st_rd_valid [NST];
  logic [NST*WAYS*TAG_W-1:0] st_rd_tag;
  logic                      s2f_valid;
  logic [1:0]                s2f_vcolor;
  logic [LINE_W-1:0]         s2f_line;
  logic [WAYS-1:0]           fs_valid, fs_dirty;
  logic [TAG_W-1:0]          fs_tag [WAYS];
  logic                      fill_valid, fill_done, evict_valid, dirty_evict_valid;
  logic [1:0]                fill_victim, fill_way_tgt;
  logic [MSHR_IDW-1:0]       fill_done_id;
  logic [LINE_W-1:0]         evict_line;
  logic                      syn_inval_en, syn_evict_swb_en;
  logic                      probe_resp_valid, probe_resp_done, probe_resp_syn_dirty;
  syn_evict_t                probe_syn;
  logic [SETS-1:0][WAYS-1:0] arr_valid_q;
  logic [MSHR_N-1:0]         mshr_valid_q, mshr_valid_a, mshr_issued_q, mshr_nofill_q;
  logic [MSHR_N-1:0]         mshr_discard_spec_q, mshr_alloc_en, mshr_valid_mask;
  logic [LINE_W-1:0]         mshr_line_q [MSHR_N];
  logic [MSHR_IDW:0]         mshr_n_valid_q;
  logic [CNT_W-1:0]          mshr_free;
  logic                      mshr_hold_valid_q, mshr_resp_valid, mshr_resp_ready;
  logic [MSHR_IDW-1:0]       mshr_hold_id_q;
  logic [7:0]                mshr_resp_id;
  logic [WB_N-1:0]           wb_valid_q;
  logic [CNT_W-1:0]          wb_count_q, wb_free;
  logic                      wb_has_room, wb_resp_valid;
  logic [SWB_N-1:0]          swb_valid_q;
  logic [SET_W-1:0]          swb_set_q [SWB_N];
  logic [1:0]                swb_way_q [SWB_N];
  logic [WBANKS-1:0]         swb_bmask_q [SWB_N];
  logic [NST-1:0]            swb_ovf_dbg;

  sva_dcache_vipt u_dut (.*);

  always_comb begin
    slot_valid           = '0;
    slot_tlb_ok          = '0;
    slot_replayed        = '0;
    for (int i = 0; i < NST; i++) begin
      st_addr[i]     = '0;
      st_rd_valid[i] = '0;
    end
    for (int i = 0; i < NLD; i++) ld_lu_way_oh[i] = '0;
    st_rd_tag            = '0;
    s2f_valid            = 1'b0;
    s2f_vcolor           = 2'd0;
    s2f_line             = '0;
    fs_valid             = '0;
    fs_dirty             = '0;
    for (int w = 0; w < WAYS; w++) fs_tag[w] = '0;
    fill_valid           = 1'b0;
    fill_victim          = 2'd0;
    fill_way_tgt         = 2'd0;
    fill_done            = 1'b0;
    fill_done_id         = '0;
    evict_valid          = 1'b0;
    evict_line           = '0;
    dirty_evict_valid    = 1'b0;
    syn_inval_en         = 1'b0;
    syn_evict_swb_en     = 1'b0;
    probe_resp_valid     = 1'b0;
    probe_resp_done      = 1'b0;
    probe_resp_syn_dirty = 1'b0;
    probe_syn            = '0;
    probe_syn.state      = SYN_IDLE;
    arr_valid_q          = '0;
    mshr_valid_q         = '0;
    mshr_valid_a         = '0;
    mshr_issued_q        = '0;
    mshr_nofill_q        = '0;
    mshr_discard_spec_q  = '0;
    mshr_alloc_en        = '0;
    mshr_valid_mask      = '0;
    for (int i = 0; i < MSHR_N; i++) mshr_line_q[i] = LINE_W'(i + 1);
    mshr_n_valid_q       = '0;
    mshr_free            = CNT_W'(MSHR_N);
    mshr_hold_valid_q    = 1'b0;
    mshr_hold_id_q       = '0;
    mshr_resp_valid      = 1'b0;
    mshr_resp_ready      = 1'b1;
    mshr_resp_id         = '0;
    wb_valid_q           = '0;
    wb_count_q           = '0;
    wb_free              = CNT_W'(WB_N);
    wb_has_room          = 1'b1;
    wb_resp_valid        = 1'b0;
    swb_valid_q          = '0;
    for (int i = 0; i < SWB_N; i++) begin
      swb_set_q[i]   = SET_W'(i);
      swb_way_q[i]   = 2'd0;
      swb_bmask_q[i] = WBANKS'(1);
    end
    swb_ovf_dbg          = '0;

    // Clean baseline activity at cyc 5..6
    if (cyc == 5) begin
      slot_valid[0]   = 1'b1;
      slot_tlb_ok[0]  = 1'b1;
      ld_lu_way_oh[0] = 4'b0010;
      mshr_valid_q[0] = 1'b1;
      mshr_valid_a[0] = 1'b1;
      mshr_valid_mask[0] = 1'b1;
      mshr_line_q[0]  = LINE_W'(26'h12345);
      mshr_n_valid_q  = (MSHR_IDW + 1)'(1);
      mshr_free       = CNT_W'(MSHR_N - 1);
    end

    // Controlled faults at cyc 8..9
    if (fault_id == 1 && cyc == 8) begin
      // FAULT 1: Duplicate VIPT tag way hit on load slot 0
      slot_valid[0]   = 1'b1;
      slot_tlb_ok[0]  = 1'b1;
      ld_lu_way_oh[0] = 4'b0101;
    end else if (fault_id == 2 && cyc == 8) begin
      // FAULT 2: Two active MSHRs allocated to the same cache line
      mshr_valid_q[0] = 1'b1;
      mshr_valid_q[1] = 1'b1;
      mshr_valid_a[0] = 1'b1;
      mshr_valid_a[1] = 1'b1;
      mshr_line_q[0]  = LINE_W'(26'h0BEEF);
      mshr_line_q[1]  = LINE_W'(26'h0BEEF);
      mshr_n_valid_q  = (MSHR_IDW + 1)'(2);
      mshr_free       = CNT_W'(MSHR_N - 2);
    end else if (fault_id == 3) begin
      // FAULT 3: Dirty synonym eviction drops writeback in SYN_EVICT_S2
      if (cyc == 8) begin
        probe_syn.state = SYN_EVICT_S1;
      end else if (cyc == 9) begin
        probe_syn.state   = SYN_EVICT_S2;
        probe_syn.mshr_id = MSHR_IDW'(0);
        probe_syn.syn_way = 2'd1;
        probe_syn.pa_line = LINE_W'(26'h1A5A5);
        mshr_valid_q[0]   = 1'b1;
        mshr_valid_a[0]   = 1'b1;
        mshr_valid_mask[0] = 1'b1;
        mshr_n_valid_q    = (MSHR_IDW + 1)'(1);
        mshr_free         = CNT_W'(MSHR_N - 1);
        fs_valid[1]       = 1'b1;
        fs_dirty[1]       = 1'b1;
        fs_tag[1]         = probe_syn.pa_line[LINE_W-1 -: TAG_W];
        wb_has_room       = 1'b1;
        evict_valid       = 1'b0; // FAULT: lost dirty writeback!
      end
    end
  end

  always_ff @(posedge clk) begin
    if (rst_n && cyc == 15) $finish;
  end
endmodule
`default_nettype wire
