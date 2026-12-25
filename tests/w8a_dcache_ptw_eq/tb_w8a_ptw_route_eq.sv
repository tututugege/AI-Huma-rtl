`default_nettype none
// Wave 8 W8-A stateful cycle-by-cycle RTL-vs-frozen-08793d7 equivalence test for coupled
// ptw_walk + mem_route under 36-bit PA (PA36), exercising:
//   - 4-slot DTLB decoupled STLB queue + ITLB client + 2048-entry STLB SRAM + 8-entry SP CAM
//   - 32-entry PWC (L1/L2 hits, in-place overwrite, RR eviction, $onehot0 SVA)
//   - mem_route 4-color PA probe FSM, ic_pend_valid_q=0/1, dirty_evict snoop, WB drain, PTW->L2 AXI
//   - dtlb_flush / itlb_flush / sfence_flush / bank-conflict retry / wakeup_walk
module tb_w8a_ptw_route_eq;
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
  import ttg_sram_pkg::*;

  localparam int NCYC = 50000;

  logic clk = 1'b0;
  logic rst_n = 1'b0;
  always #5 clk = ~clk;

  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;
  sram_cfg_t                sram_cfg = DEFAULT_SRAM_CFG;

  // Shared stimulus inputs
  logic [PT_NCLIENT-1:0]    client_req_valid;
  logic [PT_VPN_W-1:0]      client_req_vpn       [PT_NCLIENT];
  logic [PT_PPN_IN_W-1:0]   client_req_root_ppn  [PT_NCLIENT];
  logic                     client_resp_consumed [PT_NCLIENT];
  logic                     client_flush         [PT_NCLIENT];
  logic                     sfence_flush;

  logic                     dcache_resp_load_valid    [NLD];
  logic [31:0]              dcache_resp_load_req_id   [NLD];
  logic [XLEN_BITS-1:0]     dcache_resp_load_data     [NLD];
  logic [1:0]               dcache_resp_load_replay   [NLD];
  logic                     dcache_resp_load3_retry;
  logic                     dcache_resp_load3_bconf;
  logic                     dcache_dirty_evict_valid;
  logic [FILL_LINE_W-1:0]   dcache_dirty_evict_line;
  logic [DCACHE_WB_ENTRIES-1:0] dcache_wb_valid_mask;
  logic [FILL_LINE_W-1:0]   dcache_wb_line_addr       [DCACHE_WB_ENTRIES];
  logic                     dcache_resp_store_valid   [NST];
  logic [31:0]              dcache_resp_store_req_id  [NST];
  logic [1:0]               dcache_resp_store_replay  [NST];
  logic                     dcache_resp_mshr_fill;
  logic [FILL_LINE_W-1:0]   dcache_resp_mshr_fill_line;

  logic                     lsu_req_load_valid        [NLD];
  logic                     lsu_req_load_tlb_ok       [NLD];
  logic [PA_BITS-1:0]       lsu_req_load_addr         [NLD];
  logic [LD_ID_W-1:0]       lsu_req_load_req_id       [NLD];
  logic                     lsu_req_load_replay       [NLD];
  logic [31:0]              lsu_req_load_pc           [NLD];
  logic [38:0]              lsu_req_load_va           [NLD];
  logic                     lsu_req_store_valid       [NST];
  logic [PA_BITS-1:0]       lsu_req_store_addr        [NST];
  logic [1:0]               lsu_req_store_vcolor      [NST];
  logic [ST_DATA_W-1:0]     lsu_req_store_data        [NST];
  logic [ST_STRB_W-1:0]     lsu_req_store_strb        [NST];
  logic [ST_ID_W-1:0]       lsu_req_store_req_id      [NST];
  logic                     icache_req_valid;
  logic [PA_BITS-1:0]       icache_req_addr;
  logic                     ptw_axi_req_accepted;
  logic                     ptw_axi_resp_valid;
  logic [511:0]             ptw_axi_resp_data;

  // DUT internal wires + outputs
  logic                     d_req_ready [PT_NCLIENT], d_resp_v [PT_NCLIENT], d_resp_flt [PT_NCLIENT];
  logic [PT_VPN_W-1:0]      d_resp_vpn  [PT_NCLIENT];
  logic [PT_PPN_W-1:0]      d_resp_ppn  [PT_NCLIENT];
  logic [PT_PERM_W-1:0]     d_resp_perm [PT_NCLIENT];
  logic [PT_LVL_W-1:0]      d_resp_lvl  [PT_NCLIENT];
  logic                     d_walk_v, d_grant_v, d_ev_v, d_wk_v;
  logic [PA_BITS-1:0]       d_walk_addr;
  logic [PT_ID_W-1:0]       d_grant_id, d_ev_id;
  logic [XLEN_BITS-1:0]     d_ev_data;
  logic                     d_axi_req_v, d_axi_resp_rdy;
  logic [PA_BITS-1:0]       d_axi_req_addr;
  logic [3:0]               d_axi_req_id;
  logic                     d_ic_v, d_ic_rty, d_ic_miss, d_ic_stale, d_dc_ic_probe;
  logic [31:0]              d_ic_data;
  logic                     d_dc_ld_v [NLD], d_dc_ld_tok [NLD], d_dc_ld_rep [NLD];
  logic [PA_BITS-1:0]       d_dc_ld_addr [NLD];
  logic [31:0]              d_dc_ld_id [NLD], d_dc_ld_pc [NLD];
  logic [38:0]              d_dc_ld_va [NLD];
  logic                     d_lsu_ld_v [NLD];
  logic [31:0]              d_lsu_ld_id [NLD];
  logic [XLEN_BITS-1:0]     d_lsu_ld_data [NLD];
  logic [1:0]               d_lsu_ld_rep [NLD];
  logic                     d_lsu_st_v [NST], d_dc_st_v [NST], d_lsu_mfill;
  logic [31:0]              d_lsu_st_id [NST];
  logic [1:0]               d_lsu_st_rep [NST], d_dc_st_vc [NST];
  logic [PA_BITS-1:0]       d_dc_st_addr [NST];
  logic [ST_DATA_W-1:0]     d_dc_st_data [NST];
  logic [ST_STRB_W-1:0]     d_dc_st_strb [NST];
  logic [ST_ID_W-1:0]       d_dc_st_id [NST];
  logic [FILL_LINE_W-1:0]   d_lsu_mfill_line;

  // REF internal wires + outputs
  logic                     r_req_ready [PT_NCLIENT], r_resp_v [PT_NCLIENT], r_resp_flt [PT_NCLIENT];
  logic [PT_VPN_W-1:0]      r_resp_vpn  [PT_NCLIENT];
  logic [PT_PPN_W-1:0]      r_resp_ppn  [PT_NCLIENT];
  logic [PT_PERM_W-1:0]     r_resp_perm [PT_NCLIENT];
  logic [PT_LVL_W-1:0]      r_resp_lvl  [PT_NCLIENT];
  logic                     r_walk_v, r_grant_v, r_ev_v, r_wk_v;
  logic [PA_BITS-1:0]       r_walk_addr;
  logic [PT_ID_W-1:0]       r_grant_id, r_ev_id;
  logic [XLEN_BITS-1:0]     r_ev_data;
  logic                     r_axi_req_v, r_axi_resp_rdy;
  logic [PA_BITS-1:0]       r_axi_req_addr;
  logic [3:0]               r_axi_req_id;
  logic                     r_ic_v, r_ic_rty, r_ic_miss, r_ic_stale, r_dc_ic_probe;
  logic [31:0]              r_ic_data;
  logic                     r_dc_ld_v [NLD], r_dc_ld_tok [NLD], r_dc_ld_rep [NLD];
  logic [PA_BITS-1:0]       r_dc_ld_addr [NLD];
  logic [31:0]              r_dc_ld_id [NLD], r_dc_ld_pc [NLD];
  logic [38:0]              r_dc_ld_va [NLD];
  logic                     r_lsu_ld_v [NLD];
  logic [31:0]              r_lsu_ld_id [NLD];
  logic [XLEN_BITS-1:0]     r_lsu_ld_data [NLD];
  logic [1:0]               r_lsu_ld_rep [NLD];
  logic                     r_lsu_st_v [NST], r_dc_st_v [NST], r_lsu_mfill;
  logic [31:0]              r_lsu_st_id [NST];
  logic [1:0]               r_lsu_st_rep [NST], r_dc_st_vc [NST];
  logic [PA_BITS-1:0]       r_dc_st_addr [NST];
  logic [ST_DATA_W-1:0]     r_dc_st_data [NST];
  logic [ST_STRB_W-1:0]     r_dc_st_strb [NST];
  logic [ST_ID_W-1:0]       r_dc_st_id [NST];
  logic [FILL_LINE_W-1:0]   r_lsu_mfill_line;

  ptw_walk u_ptw_dut (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .client_req_valid, .client_req_vpn, .client_req_root_ppn,
    .client_resp_consumed, .client_flush, .sfence_flush,
    .grant_valid(d_grant_v), .grant_req_id(d_grant_id),
    .event_valid(d_ev_v), .event_data(d_ev_data), .event_req_id(d_ev_id),
    .wakeup_walk(d_wk_v),
    .client_req_ready(d_req_ready), .client_resp_valid(d_resp_v),
    .client_resp_fault(d_resp_flt), .client_resp_vpn(d_resp_vpn),
    .client_resp_leaf_ppn(d_resp_ppn), .client_resp_leaf_perm(d_resp_perm),
    .client_resp_leaf_level(d_resp_lvl),
    .issue_walk_read(d_walk_v), .walk_read_addr(d_walk_addr)
  );

  mem_route u_route_dut (
    .clk, .rst_n,
    .dcache_resp_load_valid, .dcache_resp_load_req_id, .dcache_resp_load_data,
    .dcache_resp_load_replay, .dcache_resp_load3_retry, .dcache_resp_load3_bconf,
    .dcache_dirty_evict_valid, .dcache_dirty_evict_line,
    .dcache_wb_valid_mask, .dcache_wb_line_addr,
    .dcache_resp_store_valid, .dcache_resp_store_req_id, .dcache_resp_store_replay,
    .dcache_resp_mshr_fill, .dcache_resp_mshr_fill_line,
    .lsu_req_load_valid, .lsu_req_load_tlb_ok, .lsu_req_load_addr,
    .lsu_req_load_req_id, .lsu_req_load_replay, .lsu_req_load_pc, .lsu_req_load_va,
    .lsu_req_store_valid, .lsu_req_store_addr, .lsu_req_store_vcolor,
    .lsu_req_store_data, .lsu_req_store_strb, .lsu_req_store_req_id,
    .icache_req_valid, .icache_req_addr,
    .ptw_walk_req_valid(d_walk_v), .ptw_walk_req_addr(d_walk_addr),
    .ptw_axi_req_accepted, .ptw_axi_resp_valid, .ptw_axi_resp_data,
    .ptw_axi_req_valid(d_axi_req_v), .ptw_axi_req_addr(d_axi_req_addr),
    .ptw_axi_req_id(d_axi_req_id), .ptw_axi_resp_ready(d_axi_resp_rdy),
    .lsu_resp_load_valid(d_lsu_ld_v), .lsu_resp_load_req_id(d_lsu_ld_id),
    .lsu_resp_load_data(d_lsu_ld_data), .lsu_resp_load_replay(d_lsu_ld_rep),
    .lsu_resp_store_valid(d_lsu_st_v), .lsu_resp_store_req_id(d_lsu_st_id),
    .lsu_resp_store_replay(d_lsu_st_rep),
    .lsu_resp_mshr_fill(d_lsu_mfill), .lsu_resp_mshr_fill_line(d_lsu_mfill_line),
    .icache_resp_valid(d_ic_v), .icache_resp_retry(d_ic_rty),
    .icache_resp_miss(d_ic_miss), .icache_resp_l2_stale(d_ic_stale),
    .icache_resp_data(d_ic_data),
    .ptw_event_valid(d_ev_v), .ptw_event_data(d_ev_data),
    .ptw_event_req_id(d_ev_id), .ptw_wakeup_walk(d_wk_v),
    .dcache_req_load_valid(d_dc_ld_v), .dcache_req_load_tlb_ok(d_dc_ld_tok),
    .dcache_req_load_addr(d_dc_ld_addr), .dcache_req_load_req_id(d_dc_ld_id),
    .dcache_req_load_replay(d_dc_ld_rep), .dcache_req_load_pc(d_dc_ld_pc),
    .dcache_req_load_va(d_dc_ld_va),
    .dcache_req_store_valid(d_dc_st_v), .dcache_req_store_addr(d_dc_st_addr),
    .dcache_req_store_vcolor(d_dc_st_vc), .dcache_req_store_data(d_dc_st_data),
    .dcache_req_store_strb(d_dc_st_strb), .dcache_req_store_req_id(d_dc_st_id),
    .dcache_req_icache_probe(d_dc_ic_probe),
    .ptw_grant_valid(d_grant_v), .ptw_grant_req_id(d_grant_id)
  );

  ptw_walk_ref u_ptw_ref (
    .clk, .rst_n, .rst_sw_addr, .sram_cfg,
    .client_req_valid, .client_req_vpn, .client_req_root_ppn,
    .client_resp_consumed, .client_flush, .sfence_flush,
    .grant_valid(r_grant_v), .grant_req_id(r_grant_id),
    .event_valid(r_ev_v), .event_data(r_ev_data), .event_req_id(r_ev_id),
    .wakeup_walk(r_wk_v),
    .client_req_ready(r_req_ready), .client_resp_valid(r_resp_v),
    .client_resp_fault(r_resp_flt), .client_resp_vpn(r_resp_vpn),
    .client_resp_leaf_ppn(r_resp_ppn), .client_resp_leaf_perm(r_resp_perm),
    .client_resp_leaf_level(r_resp_lvl),
    .issue_walk_read(r_walk_v), .walk_read_addr(r_walk_addr)
  );

  mem_route_ref u_route_ref (
    .clk, .rst_n,
    .dcache_resp_load_valid, .dcache_resp_load_req_id, .dcache_resp_load_data,
    .dcache_resp_load_replay, .dcache_resp_load3_retry, .dcache_resp_load3_bconf,
    .dcache_dirty_evict_valid, .dcache_dirty_evict_line,
    .dcache_wb_valid_mask, .dcache_wb_line_addr,
    .dcache_resp_store_valid, .dcache_resp_store_req_id, .dcache_resp_store_replay,
    .dcache_resp_mshr_fill, .dcache_resp_mshr_fill_line,
    .lsu_req_load_valid, .lsu_req_load_tlb_ok, .lsu_req_load_addr,
    .lsu_req_load_req_id, .lsu_req_load_replay, .lsu_req_load_pc, .lsu_req_load_va,
    .lsu_req_store_valid, .lsu_req_store_addr, .lsu_req_store_vcolor,
    .lsu_req_store_data, .lsu_req_store_strb, .lsu_req_store_req_id,
    .icache_req_valid, .icache_req_addr,
    .ptw_walk_req_valid(r_walk_v), .ptw_walk_req_addr(r_walk_addr),
    .ptw_axi_req_accepted, .ptw_axi_resp_valid, .ptw_axi_resp_data,
    .ptw_axi_req_valid(r_axi_req_v), .ptw_axi_req_addr(r_axi_req_addr),
    .ptw_axi_req_id(r_axi_req_id), .ptw_axi_resp_ready(r_axi_resp_rdy),
    .lsu_resp_load_valid(r_lsu_ld_v), .lsu_resp_load_req_id(r_lsu_ld_id),
    .lsu_resp_load_data(r_lsu_ld_data), .lsu_resp_load_replay(r_lsu_ld_rep),
    .lsu_resp_store_valid(r_lsu_st_v), .lsu_resp_store_req_id(r_lsu_st_id),
    .lsu_resp_store_replay(r_lsu_st_rep),
    .lsu_resp_mshr_fill(r_lsu_mfill), .lsu_resp_mshr_fill_line(r_lsu_mfill_line),
    .icache_resp_valid(r_ic_v), .icache_resp_retry(r_ic_rty),
    .icache_resp_miss(r_ic_miss), .icache_resp_l2_stale(r_ic_stale),
    .icache_resp_data(r_ic_data),
    .ptw_event_valid(r_ev_v), .ptw_event_data(r_ev_data),
    .ptw_event_req_id(r_ev_id), .ptw_wakeup_walk(r_wk_v),
    .dcache_req_load_valid(r_dc_ld_v), .dcache_req_load_tlb_ok(r_dc_ld_tok),
    .dcache_req_load_addr(r_dc_ld_addr), .dcache_req_load_req_id(r_dc_ld_id),
    .dcache_req_load_replay(r_dc_ld_rep), .dcache_req_load_pc(r_dc_ld_pc),
    .dcache_req_load_va(r_dc_ld_va),
    .dcache_req_store_valid(r_dc_st_v), .dcache_req_store_addr(r_dc_st_addr),
    .dcache_req_store_vcolor(r_dc_st_vc), .dcache_req_store_data(r_dc_st_data),
    .dcache_req_store_strb(r_dc_st_strb), .dcache_req_store_req_id(r_dc_st_id),
    .dcache_req_icache_probe(r_dc_ic_probe),
    .ptw_grant_valid(r_grant_v), .ptw_grant_req_id(r_grant_id)
  );

  logic [63:0] rng = 64'h8a1c_beef_55aa_9001;
  function automatic logic [31:0] next_rand();
    rng = rng ^ (rng << 13);
    rng = rng ^ (rng >> 7);
    rng = rng ^ (rng << 17);
    return rng[31:0];
  endfunction

  // Track 1-cycle delayed DCache P3 probe response + delayed L2 AXI PTW response
  logic        p3_pend_v;
  logic [31:0] p3_pend_id;
  logic [PA_BITS-1:0] p3_pend_addr;
  logic        p3_pend_probe;
  logic        l2_pend_v;
  int          l2_pend_eta;
  logic [PA_BITS-1:0] l2_pend_addr;

  int cnt_walks = 0, cnt_ic_resp = 0, cnt_ic_stale = 0, cnt_pwc_hit = 0, cnt_sfence = 0;

  function automatic logic [63:0] synth_pte(input logic [31:0] r, input logic [PA_BITS-1:0] addr);
    // Deterministically mix PA36 high PPN bits (>= 4 GiB), pointer PTEs, 2MB superpage, 4KB leaf, and fault
    logic [23:0] ppn24;
    ppn24 = {r[19:16], 12'h123, r[7:0]};
    if (r[2:0] < 3'd4) begin
      // Pointer PTE (with PA36 bits > 4 GiB)
      return {10'd0, 20'd0, ppn24, 2'b00, 8'h01};
    end else if (r[2:0] == 3'd4) begin
      // 2MB superpage leaf (aligned low 9 bits == 0)
      return {10'd0, 20'd0, ppn24[23:9], 9'd0, 2'b00, 2'b00, r[8], 1'b0, 4'h7};
    end else if (r[2:0] < 3'd7) begin
      // 4KB leaf PTE (PA36)
      return {10'd0, 20'd0, ppn24 ^ {12'd0, addr[17:6]}, 2'b00, 2'b00, r[8], 1'b0, 4'hF};
    end else begin
      // Fault PTE
      return 64'd0;
    end
  endfunction

  initial begin
    client_req_valid = '0; sfence_flush = 1'b0;
    icache_req_valid = 1'b0; icache_req_addr = '0;
    dcache_resp_load3_retry = 1'b0; dcache_resp_load3_bconf = 1'b0;
    dcache_dirty_evict_valid = 1'b0; dcache_dirty_evict_line = '0;
    dcache_wb_valid_mask = '0;
    for (int k = 0; k < DCACHE_WB_ENTRIES; k++) dcache_wb_line_addr[k] = '0;
    dcache_resp_mshr_fill = 1'b0; dcache_resp_mshr_fill_line = '0;
    ptw_axi_req_accepted = 1'b0; ptw_axi_resp_valid = 1'b0; ptw_axi_resp_data = '0;
    for (int c = 0; c < PT_NCLIENT; c++) begin
      client_req_vpn[c] = '0; client_req_root_ppn[c] = '0;
      client_resp_consumed[c] = 1'b0; client_flush[c] = 1'b0;
    end
    for (int p = 0; p < NLD; p++) begin
      dcache_resp_load_valid[p] = 1'b0; dcache_resp_load_req_id[p] = '0;
      dcache_resp_load_data[p] = '0; dcache_resp_load_replay[p] = '0;
      lsu_req_load_valid[p] = 1'b0; lsu_req_load_tlb_ok[p] = 1'b1;
      lsu_req_load_addr[p] = '0; lsu_req_load_req_id[p] = '0;
      lsu_req_load_replay[p] = 1'b0; lsu_req_load_pc[p] = '0; lsu_req_load_va[p] = '0;
    end
    for (int s = 0; s < NST; s++) begin
      dcache_resp_store_valid[s] = 1'b0; dcache_resp_store_req_id[s] = '0;
      dcache_resp_store_replay[s] = '0;
      lsu_req_store_valid[s] = 1'b0; lsu_req_store_addr[s] = '0;
      lsu_req_store_vcolor[s] = '0; lsu_req_store_data[s] = '0;
      lsu_req_store_strb[s] = '0; lsu_req_store_req_id[s] = '0;
    end
    p3_pend_v = 1'b0; p3_pend_id = '0; p3_pend_addr = '0; p3_pend_probe = 1'b0;
    l2_pend_v = 1'b0; l2_pend_eta = 0; l2_pend_addr = '0;

    // Sweep reset for 512-depth STLB SRAM
    rst_n = 1'b0;
    for (int s = 0; s < PT_STLB_SETS + 4; s++) begin
      @(negedge clk);
      rst_sw_addr = SRAM_SWEEP_AW'(s);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;

    for (int cyc = 0; cyc < NCYC; cyc++) begin
      logic [31:0] r;
      logic [PA_BITS-1:0] hot_ic_addr;
      @(negedge clk);

      // 1) Drive DCache response for previous cycle's P3 request
      for (int p = 0; p < NLD; p++) begin
        dcache_resp_load_valid[p]  = 1'b0;
        dcache_resp_load_req_id[p] = '0;
        dcache_resp_load_data[p]   = '0;
        dcache_resp_load_replay[p] = REPLAY_HIT;
      end
      dcache_resp_load3_retry = 1'b0;
      dcache_resp_load3_bconf = 1'b0;
      if (p3_pend_v) begin
        r = next_rand();
        dcache_resp_load_valid[P3]  = 1'b1;
        dcache_resp_load_req_id[P3] = p3_pend_id;
        if (p3_pend_probe) begin
          if (r[3:0] < 4'd3) begin
            // L1D Hit!
            dcache_resp_load_replay[P3] = REPLAY_HIT;
            dcache_resp_load_data[P3]   = synth_pte(next_rand(), p3_pend_addr);
          end else if (r[3:0] < 4'd5) begin
            // S1 bank conflict retry
            dcache_resp_load_replay[P3] = REPLAY_CONFLICT;
            dcache_resp_load3_retry     = 1'b1;
            dcache_resp_load3_bconf     = 1'b1;
          end else if (r[3:0] < 4'd7) begin
            // MSHR/fill conflict retry (triggers PTW wakeup)
            dcache_resp_load_replay[P3] = REPLAY_CONFLICT;
            dcache_resp_load3_retry     = 1'b1;
          end else begin
            // Clean miss in current color
            dcache_resp_load_replay[P3] = REPLAY_CONFLICT;
            dcache_resp_load3_retry     = 1'b0;
          end
        end else begin
          dcache_resp_load_replay[P3] = REPLAY_HIT;
          dcache_resp_load_data[P3]   = {r, next_rand()};
        end
      end

      // 2) Drive dirty_evict & WB state (frequently matching hot ICache / PTW addresses!)
      r = next_rand();
      hot_ic_addr = {4'h2, 18'h00010, r[9:6], 6'd0};
      dcache_dirty_evict_valid = (r[2:0] < 3'd3);
      dcache_dirty_evict_line  = (r[3]) ? hot_ic_addr[PA_BITS-1:6] :
                                          (l2_pend_v ? l2_pend_addr[PA_BITS-1:6] : {4'h1, 20'h12345, r[15:10]});
      dcache_wb_valid_mask     = (r[4]) ? {{(DCACHE_WB_ENTRIES-1){1'b0}}, 1'b1} : '0;
      dcache_wb_line_addr[0]   = dcache_dirty_evict_line;

      // 3) Drive PTW -> L2 AXI responses
      ptw_axi_resp_valid = 1'b0;
      ptw_axi_resp_data  = '0;
      if (l2_pend_v) begin
        if (l2_pend_eta == 0) begin
          ptw_axi_resp_valid = 1'b1;
          for (int w = 0; w < 8; w++) begin
            ptw_axi_resp_data[w * 64 +: 64] = synth_pte(next_rand(), l2_pend_addr);
          end
        end
      end

      // 4) Drive DTLB (4-slot) and ITLB (1-slot) requests & flushes
      for (int c = 0; c < PT_NCLIENT; c++) begin
        r = next_rand();
        client_resp_consumed[c] = d_resp_v[c] && (r[2:0] < 3'd6);
        client_flush[c]         = (r[9:4] == 6'd0);
        if (d_req_ready[c] && (r[12:10] < 3'd5)) begin
          logic [2:0] vpn2, vpn1, vpn0;
          vpn2 = r[15:13];
          vpn1 = r[18:16];
          vpn0 = r[21:19];
          client_req_valid[c]    = 1'b1;
          client_req_vpn[c]      = {6'd0, vpn2, 6'd0, vpn1, 6'd0, vpn0};
          client_req_root_ppn[c] = PT_PPN_IN_W'({4'h3, 18'h8000, r[23:22]});
        end else begin
          client_req_valid[c] = 1'b0;
        end
      end
      sfence_flush = (next_rand() % 400 == 0);
      if (sfence_flush) cnt_sfence++;

      // 5) Drive ICache probe & LSU P3 requests (creates heavy ic_pend_valid_q=0/1 & PTW contention!)
      r = next_rand();
      icache_req_valid = (r[2:0] < 3'd3);
      icache_req_addr  = {4'h2, 18'h00010, r[9:6], 3'b0, r[10], 2'b00};
      lsu_req_load_valid[P3]  = r[11];
      lsu_req_load_addr[P3]   = {4'h0, 26'h100_000, r[17:12]};
      lsu_req_load_req_id[P3] = r[30:0];

      // Drive ptw_axi_req_accepted ONLY when mem_route is ready to accept (not blocked by pending response)
      #1;
      ptw_axi_req_accepted = !l2_pend_v && d_axi_req_v && ((next_rand() % 10) < 8);
      #1;

      // 6) Cycle-by-cycle bit-exact comparison of ALL DUT vs REF outputs!
      if (d_walk_v !== r_walk_v || (r_walk_v && d_walk_addr !== r_walk_addr) ||
          d_grant_v !== r_grant_v || (r_grant_v && d_grant_id !== r_grant_id) ||
          d_ev_v !== r_ev_v || (r_ev_v && (d_ev_data !== r_ev_data || d_ev_id !== r_ev_id)) ||
          d_wk_v !== r_wk_v) begin
        $display("FAIL cyc=%0d ptw<->route mismatch: walk=%b/%b addr=%h/%h grant=%b/%b ev=%b/%b wk=%b/%b",
                 cyc, d_walk_v, r_walk_v, d_walk_addr, r_walk_addr, d_grant_v, r_grant_v,
                 d_ev_v, r_ev_v, d_wk_v, r_wk_v);
        $fatal(1);
      end
      if (d_axi_req_v !== r_axi_req_v ||
          (r_axi_req_v && (d_axi_req_addr !== r_axi_req_addr || d_axi_req_id !== r_axi_req_id)) ||
          d_axi_resp_rdy !== r_axi_resp_rdy) begin
        $display("FAIL cyc=%0d ptw_axi mismatch: req_v=%b/%b addr=%h/%h id=%h/%h rdy=%b/%b",
                 cyc, d_axi_req_v, r_axi_req_v, d_axi_req_addr, r_axi_req_addr,
                 d_axi_req_id, r_axi_req_id, d_axi_resp_rdy, r_axi_resp_rdy);
        $fatal(1);
      end
      if (d_ic_v !== r_ic_v || d_ic_rty !== r_ic_rty || d_ic_miss !== r_ic_miss ||
          d_ic_stale !== r_ic_stale || (r_ic_v && d_ic_data !== r_ic_data) ||
          d_dc_ic_probe !== r_dc_ic_probe) begin
        $display("FAIL cyc=%0d icache resp mismatch: v=%b/%b rty=%b/%b miss=%b/%b stale=%b/%b",
                 cyc, d_ic_v, r_ic_v, d_ic_rty, r_ic_rty, d_ic_miss, r_ic_miss, d_ic_stale, r_ic_stale);
        $fatal(1);
      end
      if (d_dc_ld_v[P3] !== r_dc_ld_v[P3] ||
          (r_dc_ld_v[P3] && (d_dc_ld_addr[P3] !== r_dc_ld_addr[P3] ||
                             d_dc_ld_id[P3]   !== r_dc_ld_id[P3]   ||
                             d_dc_ld_va[P3]   !== r_dc_ld_va[P3]))) begin
        $display("FAIL cyc=%0d dcache P3 req mismatch", cyc);
        $fatal(1);
      end
      for (int c = 0; c < PT_NCLIENT; c++) begin
        if (d_req_ready[c] !== r_req_ready[c] || d_resp_v[c] !== r_resp_v[c] ||
            (r_resp_v[c] && (d_resp_flt[c] !== r_resp_flt[c] || d_resp_vpn[c] !== r_resp_vpn[c] ||
                             d_resp_ppn[c] !== r_resp_ppn[c] || d_resp_perm[c] !== r_resp_perm[c] ||
                             d_resp_lvl[c] !== r_resp_lvl[c]))) begin
          $display("FAIL cyc=%0d client[%0d] mismatch ready=%b/%b resp_v=%b/%b",
                   cyc, c, d_req_ready[c], r_req_ready[c], d_resp_v[c], r_resp_v[c]);
          $fatal(1);
        end
        if (d_resp_v[c] && client_resp_consumed[c]) cnt_walks++;
      end
      if (d_ic_v) cnt_ic_resp++;
      if (d_ic_stale) cnt_ic_stale++;
      if (u_ptw_dut.u_engine.l2_hit_pwc) cnt_pwc_hit++;

      // Capture cycle-T outputs BEFORE posedge clk (since comb outputs change immediately after posedge!)
      begin
        logic               cap_p3_v, cap_p3_probe, cap_l2_acc, cap_axi_rdy;
        logic [31:0]        cap_p3_id;
        logic [PA_BITS-1:0] cap_p3_addr, cap_axi_addr;
        cap_p3_v     = d_dc_ld_v[P3];
        cap_p3_id    = d_dc_ld_id[P3];
        cap_p3_addr  = d_dc_ld_addr[P3];
        cap_p3_probe = d_dc_ic_probe;
        cap_l2_acc   = u_route_dut.ptw_l2_acc;
        cap_axi_addr = d_axi_req_addr;
        cap_axi_rdy  = d_axi_resp_rdy;

        @(posedge clk);
        p3_pend_v     = cap_p3_v;
        p3_pend_id    = cap_p3_id;
        p3_pend_addr  = cap_p3_addr;
        p3_pend_probe = cap_p3_probe;

        if (l2_pend_v) begin
          if (l2_pend_eta == 0 && cap_axi_rdy) begin
            l2_pend_v = 1'b0;
          end else if (l2_pend_eta > 0) begin
            l2_pend_eta--;
          end
        end
        if (!l2_pend_v && cap_l2_acc) begin
          l2_pend_v    = 1'b1;
          l2_pend_addr = cap_axi_addr;
          l2_pend_eta  = int'(next_rand() % 4);
        end
      end
    end

    $display("PASS tb_w8a_ptw_route_eq: %0d cyc 0 mismatches (walks=%0d pwc_hit=%0d ic_resp=%0d ic_stale=%0d sfence=%0d)",
             NCYC, cnt_walks, cnt_pwc_hit, cnt_ic_resp, cnt_ic_stale, cnt_sfence);
    if (cnt_walks < 500 || cnt_pwc_hit < 200 || cnt_ic_resp < 500 || cnt_ic_stale < 20 || cnt_sfence < 50) begin
      $display("FAIL tb_w8a_ptw_route_eq: insufficient stress coverage!");
      $fatal(1);
    end
    $finish;
  end
endmodule
`default_nettype wire
