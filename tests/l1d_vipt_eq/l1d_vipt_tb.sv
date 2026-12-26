`default_nettype none
// Directed unit & race-condition testbench for 64 KiB 4-way VIPT L1D Scheme B:
//   Test 1: 3-Color Burst Tag Probe (P0->P1->P2) + Clean Synonym Eviction (SYN_EVICT_S1/S2)
//   Test 2: dcache_swb dirty-byte merge on dirty synonym eviction + SWB clear
//   Test 3: MSHR dirty-eviction race (speculative AR -> stale R discard/hold drop -> WB drain -> clean AR)
//   Test 4: mem_route PTW 4-color L1D hit + PTW cross-color dirty-eviction race (snoop -> WB wait -> clean L2)
//   Test 5: mem_route ICache cross-color dirty-eviction race -> icache_resp_l2_stale assertion
//   Test 6: lp_wcb same-PA different-vcolor no-merge & drain serialization
module l1d_vipt_tb;
  import ttg_cfg_pkg::*;
  import memcpu_pkg::*;
  import dcache_pkg::*;
  import ttg_sram_pkg::SRAM_SWEEP_AW;
  import lp_pkg::*;

  logic clk = 1'b0;
  always #5 clk = ~clk;

  logic rst_n = 1'b0;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr = '0;

  // =========================================================================
  // DUT 1: mem_route + dcache
  // =========================================================================
  logic        lsu_req_load_valid   [NLD];
  logic        lsu_req_load_tlb_ok  [NLD];
  logic [31:0] lsu_req_load_addr    [NLD];
  logic [LD_ID_W-1:0] lsu_req_load_req_id [NLD];
  logic        lsu_req_load_replay  [NLD];
  logic [31:0] lsu_req_load_pc      [NLD];
  logic [38:0] lsu_req_load_va      [NLD];

  logic        lsu_req_store_valid  [NST];
  logic [31:0] lsu_req_store_addr   [NST];
  logic [1:0]  lsu_req_store_vcolor [NST];
  logic [ST_DATA_W-1:0] lsu_req_store_data [NST];
  logic [ST_STRB_W-1:0] lsu_req_store_strb [NST];
  logic [ST_ID_W-1:0]  lsu_req_store_req_id [NST];

  logic        icache_req_valid;
  logic [31:0] icache_req_addr;
  logic        ptw_walk_req_valid;
  logic [31:0] ptw_walk_req_addr;

  // mem_route <-> dcache wires
  logic        mr_dc_ld_v      [NLD];
  logic        mr_dc_ld_tlb    [NLD];
  logic [31:0] mr_dc_ld_addr   [NLD];
  logic [31:0] mr_dc_ld_id     [NLD];
  logic        mr_dc_ld_rep    [NLD];
  logic [31:0] mr_dc_ld_pc     [NLD];
  logic [38:0] mr_dc_ld_va     [NLD];
  logic        mr_dc_st_v      [NST];
  logic [31:0] mr_dc_st_addr   [NST];
  logic [1:0]  mr_dc_st_vc     [NST];
  logic [ST_DATA_W-1:0] mr_dc_st_data [NST];
  logic [ST_STRB_W-1:0] mr_dc_st_strb [NST];
  logic [ST_ID_W-1:0]  mr_dc_st_id [NST];
  logic [31:0]         mr_dc_st_id32 [NST];
  logic        mr_dc_ic_probe;

  logic        dc_ld_v      [NLD];
  logic [DW-1:0] dc_ld_data [NLD];
  logic [31:0] dc_ld_id     [NLD];
  logic        dc_ld_retry  [NLD];
  logic        dc_ld_bconf  [NLD];
  logic [1:0]  dc_ld_rep    [NLD];
  logic        dc_st_v      [NST];
  logic [1:0]  dc_st_rep    [NST];
  logic [31:0] dc_st_id     [NST];
  logic        dc_ld_rbusy  [NLD];
  logic        dc_st_rbusy  [NST];
  logic        dc_mshr_fill;
  logic [31:0] dc_mshr_fill_addr;
  logic        dc_de_v;
  logic [LINE_W-1:0] dc_de_line;
  logic [WB_N-1:0]   dc_wb_vmask;
  logic [LINE_W-1:0] dc_wb_laddr [WB_N];

  // mem_route outputs
  logic        lsu_resp_ld_v    [NLD];
  logic [31:0] lsu_resp_ld_id   [NLD];
  logic [DW-1:0] lsu_resp_ld_data [NLD];
  logic [1:0]  lsu_resp_ld_rep  [NLD];
  logic        lsu_resp_st_v    [NST];
  logic [31:0] lsu_resp_st_id   [NST];
  logic [1:0]  lsu_resp_st_rep  [NST];
  logic        lsu_resp_mshr_fill;
  logic [FILL_LINE_W-1:0] lsu_resp_mshr_fill_line;
  logic        icache_resp_valid;
  logic        icache_resp_retry;
  logic        icache_resp_miss;
  logic        icache_resp_l2_stale;
  logic [31:0] icache_resp_data;
  logic        ptw_event_valid;
  logic [DW-1:0] ptw_event_data;
  logic [PT_ID_W-1:0] ptw_event_req_id;
  logic        ptw_wakeup_walk;
  logic        ptw_grant_valid;
  logic [PT_ID_W-1:0] ptw_grant_req_id;

  // AXI signals
  logic        mshr_req_valid;
  logic [31:0] mshr_req_addr;
  logic [MSHR_IDW-1:0] mshr_req_id;
  logic [11:0] mshr_req_pc_hash;
  logic        mshr_resp_ready;
  logic        mshr_req_accepted;
  logic [7:0]  mshr_req_accepted_id;
  logic        mshr_resp_valid;
  logic [7:0]  mshr_resp_id;
  logic [31:0] mshr_resp_data [WORDS];

  logic        wb_req_valid;
  logic [31:0] wb_req_addr;
  logic [31:0] wb_req_data [WORDS];
  logic        wb_req_accepted;
  logic        wb_resp_valid;

  logic        ptw_axi_req_valid;
  logic [31:0] ptw_axi_req_addr;
  logic [3:0]  ptw_axi_req_id;
  logic        ptw_axi_resp_ready;
  logic        ptw_axi_req_accepted;
  logic        ptw_axi_resp_valid;
  logic [511:0] ptw_axi_resp_data;

  // Prefetch DTLB unused
  logic [NLD-1:0] pf_xq_v, pf_xq_llc;
  logic [38:0]    pf_xq_va [NLD];
  logic [LINE_W-1:0] pf_xans_line [NLD];
  logic [1:0]        pf_xans_vcolor [NLD];
  always_comb begin
    for (int i = 0; i < NLD; i++) begin
      pf_xans_line[i]   = '0;
      pf_xans_vcolor[i] = 2'd0;
    end
    for (int i = 0; i < NST; i++) begin
      mr_dc_st_id32[i]  = {{(32-ST_ID_W){1'b0}}, mr_dc_st_id[i]};
    end
  end

  mem_route u_mr (
    .clk(clk), .rst_n(rst_n),
    .dcache_resp_load_valid(dc_ld_v),
    .dcache_resp_load_req_id(dc_ld_id),
    .dcache_resp_load_data(dc_ld_data),
    .dcache_resp_load_replay(dc_ld_rep),
    .dcache_resp_load3_retry(dc_ld_retry[3]),
    .dcache_resp_load3_bconf(dc_ld_bconf[3]),
    .dcache_dirty_evict_valid(dc_de_v),
    .dcache_dirty_evict_line(dc_de_line),
    .dcache_wb_valid_mask(dc_wb_vmask),
    .dcache_wb_line_addr(dc_wb_laddr),
    .dcache_resp_store_valid(dc_st_v),
    .dcache_resp_store_req_id(dc_st_id),
    .dcache_resp_store_replay(dc_st_rep),
    .dcache_resp_mshr_fill(dc_mshr_fill),
    .dcache_resp_mshr_fill_line(dc_mshr_fill_addr[31:6]),
    .lsu_req_load_valid(lsu_req_load_valid),
    .lsu_req_load_tlb_ok(lsu_req_load_tlb_ok),
    .lsu_req_load_addr(lsu_req_load_addr),
    .lsu_req_load_req_id(lsu_req_load_req_id),
    .lsu_req_load_replay(lsu_req_load_replay),
    .lsu_req_load_pc(lsu_req_load_pc),
    .lsu_req_load_va(lsu_req_load_va),
    .lsu_req_store_valid(lsu_req_store_valid),
    .lsu_req_store_addr(lsu_req_store_addr),
    .lsu_req_store_vcolor(lsu_req_store_vcolor),
    .lsu_req_store_data(lsu_req_store_data),
    .lsu_req_store_strb(lsu_req_store_strb),
    .lsu_req_store_req_id(lsu_req_store_req_id),
    .icache_req_valid(icache_req_valid),
    .icache_req_addr(icache_req_addr),
    .ptw_walk_req_valid(ptw_walk_req_valid),
    .ptw_walk_req_addr(ptw_walk_req_addr),
    .ptw_axi_req_accepted(ptw_axi_req_accepted),
    .ptw_axi_resp_valid(ptw_axi_resp_valid),
    .ptw_axi_resp_data(ptw_axi_resp_data),
    .ptw_axi_req_valid(ptw_axi_req_valid),
    .ptw_axi_req_addr(ptw_axi_req_addr),
    .ptw_axi_req_id(ptw_axi_req_id),
    .ptw_axi_resp_ready(ptw_axi_resp_ready),
    .lsu_resp_load_valid(lsu_resp_ld_v),
    .lsu_resp_load_req_id(lsu_resp_ld_id),
    .lsu_resp_load_data(lsu_resp_ld_data),
    .lsu_resp_load_replay(lsu_resp_ld_rep),
    .lsu_resp_store_valid(lsu_resp_st_v),
    .lsu_resp_store_req_id(lsu_resp_st_id),
    .lsu_resp_store_replay(lsu_resp_st_rep),
    .lsu_resp_mshr_fill(lsu_resp_mshr_fill),
    .lsu_resp_mshr_fill_line(lsu_resp_mshr_fill_line),
    .icache_resp_valid(icache_resp_valid),
    .icache_resp_retry(icache_resp_retry),
    .icache_resp_miss(icache_resp_miss),
    .icache_resp_l2_stale(icache_resp_l2_stale),
    .icache_resp_data(icache_resp_data),
    .ptw_event_valid(ptw_event_valid),
    .ptw_event_data(ptw_event_data),
    .ptw_event_req_id(ptw_event_req_id),
    .ptw_wakeup_walk(ptw_wakeup_walk),
    .dcache_req_load_valid(mr_dc_ld_v),
    .dcache_req_load_tlb_ok(mr_dc_ld_tlb),
    .dcache_req_load_addr(mr_dc_ld_addr),
    .dcache_req_load_req_id(mr_dc_ld_id),
    .dcache_req_load_replay(mr_dc_ld_rep),
    .dcache_req_load_pc(mr_dc_ld_pc),
    .dcache_req_load_va(mr_dc_ld_va),
    .dcache_req_store_valid(mr_dc_st_v),
    .dcache_req_store_addr(mr_dc_st_addr),
    .dcache_req_store_vcolor(mr_dc_st_vc),
    .dcache_req_store_data(mr_dc_st_data),
    .dcache_req_store_strb(mr_dc_st_strb),
    .dcache_req_store_req_id(mr_dc_st_id),
    .dcache_req_icache_probe(mr_dc_ic_probe),
    .ptw_grant_valid(ptw_grant_valid),
    .ptw_grant_req_id(ptw_grant_req_id)
  );

  dcache u_dc (
    .clk(clk), .rst_n(rst_n), .rst_sw_addr(rst_sw_addr),
    .ld_req_valid(mr_dc_ld_v),
    .ld_req_tlb_ok(mr_dc_ld_tlb),
    .ld_req_addr(mr_dc_ld_addr),
    .ld_req_id(mr_dc_ld_id),
    .ld_req_replay(mr_dc_ld_rep),
    .ld_req_pc(mr_dc_ld_pc),
    .ld_req_va(mr_dc_ld_va),
    .st_req_valid(mr_dc_st_v),
    .st_req_addr(mr_dc_st_addr),
    .st_req_vcolor(mr_dc_st_vc),
    .st_req_data(mr_dc_st_data),
    .st_req_strb(mr_dc_st_strb),
    .st_req_id(mr_dc_st_id32),
    .icache_req(mr_dc_ic_probe ? 3'd3 : 3'd7),
    .pmu_dc_ld_hit_q(),
    .pmu_dc_ld_miss_q(),
    .mshr_req_accepted(mshr_req_accepted),
    .mshr_req_accepted_id(mshr_req_accepted_id),
    .mshr_resp_valid(mshr_resp_valid),
    .mshr_resp_id(mshr_resp_id),
    .mshr_resp_data(mshr_resp_data),
    .wb_req_accepted(wb_req_accepted),
    .wb_resp_valid(wb_resp_valid),
    .ld_resp_valid(dc_ld_v),
    .ld_resp_data(dc_ld_data),
    .ld_resp_id(dc_ld_id),
    .ld_resp_retry(dc_ld_retry),
    .ld_resp_bconf(dc_ld_bconf),
    .ld_resp_replay(dc_ld_rep),
    .st_resp_valid(dc_st_v),
    .st_resp_replay(dc_st_rep),
    .st_resp_id(dc_st_id),
    .ld_retry_busy(dc_ld_rbusy),
    .st_retry_busy(dc_st_rbusy),
    .mshr_fill(dc_mshr_fill),
    .mshr_fill_addr(dc_mshr_fill_addr),
    .dirty_evict_valid(dc_de_v),
    .dirty_evict_line(dc_de_line),
    .wb_valid_mask(dc_wb_vmask),
    .wb_line_addr(dc_wb_laddr),
    .mshr_req_valid(mshr_req_valid),
    .mshr_req_addr(mshr_req_addr),
    .mshr_req_id(mshr_req_id),
    .mshr_req_pc_hash(mshr_req_pc_hash),
    .mshr_resp_ready(mshr_resp_ready),
    .pf_xq_v(pf_xq_v), .pf_xq_va(pf_xq_va), .pf_xq_llc(pf_xq_llc),
    .pf_xq_pop(3'd0), .pf_xans_v('0), .pf_xans_line(pf_xans_line),
    .pf_xans_llc('0), .pf_xans_vcolor(pf_xans_vcolor),
    .wb_req_valid(wb_req_valid),
    .wb_req_addr(wb_req_addr),
    .wb_req_data(wb_req_data),
    .ext_pf_valid(),
    .ext_pf_line(),
    .ext_pf_near_full(1'b0)
  );

  // =========================================================================
  // DUT 2: lp_wcb (standalone VIPT color no-merge & drain serialization)
  // =========================================================================
  lp_stq_t               wcb_sq [SQ];
  logic [SQ-1:0]         wcb_win13;
  logic [SQW-1:0]        wcb_head_q;
  logic [NST_DC-1:0]     wcb_retry_busy, wcb_dcs_v;
  logic [31:0]           wcb_dcs_id [NST_DC];
  logic [1:0]            wcb_dcs_rep [NST_DC];
  logic [WCB_ENQ_W-1:0]  wcb_enq_pop;
  logic [NST_DC-1:0]     wcb_req_v;
  logic [31:0]           wcb_req_a [NST_DC];
  logic [1:0]            wcb_req_vc [NST_DC];
  logic [DST_DATA_W-1:0] wcb_req_d [NST_DC];
  logic [DST_STRB_W-1:0] wcb_req_strb [NST_DC];
  logic [SQW-1:0]        wcb_req_id [NST_DC];
  logic [NWCB-1:0]       wcb_valid_o, wcb_drain_hit_o;
  logic [LINEW-1:0]      wcb_line_o [NWCB];
  logic [DST_STRB_W-1:0] wcb_bmask_o [NWCB];
  logic [DST_DATA_W-1:0] wcb_data_o [NWCB];
  logic                  wcb_any_valid_o;

  lp_wcb u_wcb (
    .clk(clk), .rst_n(rst_n),
    .sq(wcb_sq), .win13(wcb_win13), .head_q(wcb_head_q), .head_oh_q(SQ'(1) << wcb_head_q),
    .retry_busy(wcb_retry_busy),
    .dcs_valid(wcb_dcs_v), .dcs_req_id(wcb_dcs_id), .dcs_replay(wcb_dcs_rep),
    .fill_v(1'b0), .fill_line('0),
    .enq_pop(wcb_enq_pop),
    .req_valid(wcb_req_v), .req_addr(wcb_req_a), .req_vcolor(wcb_req_vc),
    .req_data(wcb_req_d), .req_strb(wcb_req_strb), .req_id(wcb_req_id),
    .wcb_valid(wcb_valid_o), .wcb_line(wcb_line_o),
    .wcb_bmask(wcb_bmask_o), .wcb_data(wcb_data_o),
    .wcb_any_valid(wcb_any_valid_o), .wcb_drain_hit_mask(wcb_drain_hit_o)
  );

  // =========================================================================
  // Backing L2 Memory Model (1024 x 64B lines = 64 KiB PA 0x0000..0xFFFF)
  // =========================================================================
  logic [511:0] l2_mem [0:1023];
  int           cfg_l2_rd_lat = 3;
  int           cfg_wb_lat    = 6;

  // MSHR Read Queue (up to 16 inflight)
  typedef struct {
    logic         valid;
    logic [7:0]   id;
    logic [31:0]  addr;
    logic [511:0] data;
    int           cnt;
  } rd_q_t;
  rd_q_t rdq [16];

  // WB Write pipeline (1 inflight at a time, matching dcache_wb)
  logic         wb_pend_v;
  logic [31:0]  wb_pend_addr;
  logic [511:0] wb_pend_data;
  int           wb_pend_cnt;
  int           wb_commit_cnt;

  // PTW AXI Read pipeline
  logic         ptw_pend_v;
  logic [31:0]  ptw_pend_addr;
  logic [511:0] ptw_pend_data;
  int           ptw_pend_cnt;

  // Combinational AXI response + registered AXI accept handshakes (matching axi_interconnect!)
  int rd_ready_idx;
  logic mshr_acc_q, wb_acc_q, ptw_acc_q;
  logic [7:0] mshr_acc_id_q;
  always_comb begin
    mshr_req_accepted    = mshr_acc_q;
    mshr_req_accepted_id = mshr_acc_id_q;
    wb_req_accepted      = wb_acc_q;
    ptw_axi_req_accepted = ptw_acc_q;

    rd_ready_idx = -1;
    for (int i = 0; i < 16; i++) begin
      if (rdq[i].valid && rdq[i].cnt == 0 && rd_ready_idx == -1) rd_ready_idx = i;
    end
    mshr_resp_valid = (rd_ready_idx != -1);
    mshr_resp_id    = (rd_ready_idx != -1) ? rdq[rd_ready_idx].id : 8'd0;
    for (int w = 0; w < WORDS; w++) begin
      mshr_resp_data[w] = (rd_ready_idx != -1) ? rdq[rd_ready_idx].data[w*32 +: 32] : 32'd0;
    end

    wb_resp_valid        = wb_pend_v && (wb_pend_cnt == 0);
    ptw_axi_resp_valid   = ptw_pend_v && (ptw_pend_cnt == 0);
    ptw_axi_resp_data    = ptw_pend_v ? ptw_pend_data : 512'd0;
  end

  always_ff @(posedge clk) begin
    if (!rst_n) begin
      for (int i = 0; i < 16; i++) begin
        rdq[i].valid <= 1'b0;
        rdq[i].id    <= 8'd0;
        rdq[i].addr  <= 32'd0;
        rdq[i].data  <= 512'd0;
        rdq[i].cnt   <= 0;
      end
      mshr_acc_q    <= 1'b0;
      mshr_acc_id_q <= 8'd0;
      wb_acc_q      <= 1'b0;
      ptw_acc_q     <= 1'b0;
      wb_pend_v     <= 1'b0;
      wb_pend_addr  <= 32'd0;
      wb_pend_data  <= 512'd0;
      wb_pend_cnt   <= 0;
      wb_commit_cnt <= 0;
      ptw_pend_v    <= 1'b0;
      ptw_pend_addr <= 32'd0;
      ptw_pend_data <= 512'd0;
      ptw_pend_cnt  <= 0;
    end else begin
      mshr_acc_q <= 1'b0;
      wb_acc_q   <= 1'b0;
      ptw_acc_q  <= 1'b0;

      // 1. WB write completion commits to L2 memory!
      if (wb_pend_v) begin
        if (wb_pend_cnt == 0) begin
          l2_mem[wb_pend_addr[15:6]] <= wb_pend_data;
          wb_pend_v     <= 1'b0;
          wb_commit_cnt <= wb_commit_cnt + 1;
        end else begin
          wb_pend_cnt <= wb_pend_cnt - 1;
        end
      end else if (wb_req_valid && !wb_acc_q) begin
        wb_acc_q     <= 1'b1;
        wb_pend_v    <= 1'b1;
        wb_pend_addr <= wb_req_addr;
        for (int w = 0; w < WORDS; w++) wb_pend_data[w*32 +: 32] <= wb_req_data[w];
        wb_pend_cnt  <= cfg_wb_lat;
      end

      // 2. MSHR Read Queue tick & accept
      for (int i = 0; i < 16; i++) begin
        if (rdq[i].valid && rdq[i].cnt > 0) rdq[i].cnt <= rdq[i].cnt - 1;
      end
      if (mshr_resp_valid && mshr_resp_ready && rd_ready_idx != -1) begin
        rdq[rd_ready_idx].valid <= 1'b0;
      end
      if (mshr_req_valid && !(mshr_acc_q && mshr_acc_id_q == {4'd0, mshr_req_id})) begin
        // Snapshot L2 data at AR acceptance time (simulates reading stale L2 before WB completes!)
        int slot;
        slot = -1;
        for (int i = 0; i < 16; i++) begin
          if (!rdq[i].valid && slot == -1) slot = i;
        end
        if (slot != -1) begin
          mshr_acc_q      <= 1'b1;
          mshr_acc_id_q   <= {4'd0, mshr_req_id};
          rdq[slot].valid <= 1'b1;
          rdq[slot].id    <= {4'd0, mshr_req_id};
          rdq[slot].addr  <= mshr_req_addr;
          rdq[slot].data  <= l2_mem[mshr_req_addr[15:6]];
          rdq[slot].cnt   <= cfg_l2_rd_lat;
        end
      end

      // 3. PTW AXI Read tick & accept
      if (ptw_pend_v) begin
        if (ptw_pend_cnt == 0) begin
          if (ptw_axi_resp_ready) ptw_pend_v <= 1'b0;
        end else begin
          ptw_pend_cnt <= ptw_pend_cnt - 1;
        end
      end else if (ptw_axi_req_valid && !ptw_acc_q) begin
        ptw_acc_q     <= 1'b1;
        ptw_pend_v    <= 1'b1;
        ptw_pend_addr <= ptw_axi_req_addr;
        ptw_pend_data <= l2_mem[ptw_axi_req_addr[15:6]];
        ptw_pend_cnt  <= cfg_l2_rd_lat;
      end
    end
  end

  // =========================================================================
  // Helper Tasks
  // =========================================================================
  function automatic logic [38:0] mk_va(input logic [1:0] vc, input logic [31:0] pa);
    return {25'h0, vc, pa[11:0]};
  endfunction

  task automatic clear_inputs();
    for (int i = 0; i < NLD; i++) begin
      lsu_req_load_valid[i]  = 1'b0;
      lsu_req_load_tlb_ok[i] = 1'b0;
      lsu_req_load_addr[i]   = 32'd0;
      lsu_req_load_req_id[i] = '0;
      lsu_req_load_replay[i] = 1'b0;
      lsu_req_load_pc[i]     = 32'h8000_0000;
      lsu_req_load_va[i]     = 39'd0;
    end
    for (int i = 0; i < NST; i++) begin
      lsu_req_store_valid[i]  = 1'b0;
      lsu_req_store_addr[i]   = 32'd0;
      lsu_req_store_vcolor[i] = 2'd0;
      lsu_req_store_data[i]   = '0;
      lsu_req_store_strb[i]   = '0;
      lsu_req_store_req_id[i] = '0;
    end
    icache_req_valid   = 1'b0;
    icache_req_addr    = 32'd0;
    ptw_walk_req_valid = 1'b0;
    ptw_walk_req_addr  = 32'd0;
  endtask

  task automatic step(input int n);
    for (int i = 0; i < n; i++) @(posedge clk);
  endtask

  // Blocking Load on port 0 (retries until REPLAY_HIT)
  task automatic do_load(
    input  logic [31:0] pa,
    input  logic [1:0]  vc,
    output logic [63:0] rdata
  );
    int cyc;
    logic got_hit;
    got_hit = 1'b0;
    rdata   = 64'd0;
    for (cyc = 0; cyc < 200 && !got_hit; cyc++) begin
      @(negedge clk);
      lsu_req_load_valid[0]  = 1'b1;
      lsu_req_load_tlb_ok[0] = 1'b1;
      lsu_req_load_addr[0]   = pa;
      lsu_req_load_req_id[0] = LD_ID_W'(10'h01);
      lsu_req_load_replay[0] = (cyc > 0);
      lsu_req_load_va[0]     = mk_va(vc, pa);
      @(posedge clk);
      #1;
      lsu_req_load_valid[0] = 1'b0;
      // Wait for response (2 cycles after issue, or immediate if retrying)
      for (int w = 0; w < 6 && !got_hit; w++) begin
        if (lsu_resp_ld_v[0]) begin
          if (lsu_resp_ld_rep[0] == REPLAY_HIT) begin
            rdata   = lsu_resp_ld_data[0];
            got_hit = 1'b1;
          end else begin
            break;
          end
        end
        @(posedge clk);
        #1;
      end
      if (!got_hit) begin
        // Wait a few cycles for fill/probe to progress
        step(2);
      end
    end
    if (!got_hit) begin
      $display("FAIL: do_load(pa=%h, vc=%0d) timed out!", pa, vc);
      $fatal(1);
    end
  endtask

  // Blocking Store on port 0 (retries until REPLAY_HIT)
  task automatic do_store(
    input logic [31:0] pa,
    input logic [1:0]  vc,
    input logic [63:0] wdata,
    input logic [7:0]  strb
  );
    int cyc;
    logic got_hit;
    got_hit = 1'b0;
    for (cyc = 0; cyc < 200 && !got_hit; cyc++) begin
      @(negedge clk);
      lsu_req_store_valid[0]  = 1'b1;
      lsu_req_store_addr[0]   = {pa[31:6], 6'd0};
      lsu_req_store_vcolor[0] = vc;
      lsu_req_store_data[0]   = ST_DATA_W'(wdata) << (pa[5:0] * 8);
      lsu_req_store_strb[0]   = ST_STRB_W'(strb) << pa[5:0];
      lsu_req_store_req_id[0] = ST_ID_W'(6'h01);
      @(posedge clk);
      #1;
      lsu_req_store_valid[0] = 1'b0;
      for (int w = 0; w < 6 && !got_hit; w++) begin
        if (lsu_resp_st_v[0]) begin
          if (lsu_resp_st_rep[0] == REPLAY_HIT) begin
            got_hit = 1'b1;
          end else begin
            break;
          end
        end
        @(posedge clk);
        #1;
      end
      if (!got_hit) step(2);
    end
    if (!got_hit) begin
      $display("FAIL: do_store(pa=%h, vc=%0d) timed out!", pa, vc);
      $fatal(1);
    end
  endtask

  // =========================================================================
  // Main Test Sequence
  // =========================================================================
  logic [63:0] got;
  int          wb_before;
  logic        saw_ptw_ev, saw_ic_stale;
  logic [63:0] ptw_got;

  initial begin
    clear_inputs();
    for (int i = 0; i < 1024; i++) l2_mem[i] = '0;
    for (int i = 0; i < SQ; i++) wcb_sq[i] = '0;
    wcb_win13      = '0;
    wcb_head_q     = '0;
    wcb_retry_busy = '0;
    wcb_dcs_v      = '0;
    for (int i = 0; i < NST_DC; i++) begin
      wcb_dcs_id[i]  = 32'd0;
      wcb_dcs_rep[i] = 2'd0;
    end

    // Reset + full SRAM/valid sweep (260 cycles)
    rst_n = 1'b0;
    for (int i = 0; i < 260; i++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(i);
      @(posedge clk);
    end
    rst_n = 1'b1;
    step(4);

    // -----------------------------------------------------------------------
    // TEST 1: 3-Color Burst Probe (P0->P1->P2) + Clean Synonym Eviction
    // -----------------------------------------------------------------------
    l2_mem[32'h1000 >> 6] = {448'd0, 64'hCAFE_0001_1234_5678};
    wb_before = wb_commit_cnt;
    do_load(32'h1000, 2'd0, got);
    if (got !== 64'hCAFE_0001_1234_5678) begin
      $display("FAIL T1a: cold load got=%h", got); $fatal(1);
    end
    // Now load same PA at vcolor=2 -> clean synonym eviction at vcolor=0, zero WB commits
    do_load(32'h1000, 2'd2, got);
    if (got !== 64'hCAFE_0001_1234_5678) begin
      $display("FAIL T1b: clean syn load got=%h", got); $fatal(1);
    end
    if (wb_commit_cnt != wb_before) begin
      $display("FAIL T1c: clean synonym unexpectedly triggered WB commit (%0d != %0d)", wb_commit_cnt, wb_before);
      $fatal(1);
    end
    $display("PASS Test 1: 3-Color Burst Probe + Clean Synonym Eviction");

    // -----------------------------------------------------------------------
    // TEST 2: dcache_swb dirty-byte merge on dirty synonym eviction + SWB clear
    // -----------------------------------------------------------------------
    l2_mem[32'h2000 >> 6] = {448'd0, 64'h1111_2222_3333_4444};
    l2_mem[32'h2040 >> 6] = {448'd0, 64'hAAAA_BBBB_CCCC_DDDD};
    l2_mem[32'h2080 >> 6] = {448'd0, 64'h5555_6666_7777_8888};
    // Fill 3 clean lines at vcolor=0
    do_load(32'h2000, 2'd0, got);
    do_load(32'h2040, 2'd0, got);
    do_load(32'h2080, 2'd0, got);
    // Trigger cross-color Load miss to 0x2000 at vcolor=1 FIRST, then enqueue 0x2040/0x2080/0x2000
    // stores while keeping bank 0 busy with clean loads so 0x2000 is GUARANTEED to sit in dcache_swb
    // when SYN_EVICT_S2 evicts 0x2000!
    @(negedge clk);
    lsu_req_load_valid[0]  = 1'b1; lsu_req_load_tlb_ok[0] = 1'b1;
    lsu_req_load_addr[0]   = 32'h2000; lsu_req_load_req_id[0] = LD_ID_W'(10'h20);
    lsu_req_load_va[0]     = mk_va(2'd1, 32'h2000);
    @(posedge clk); #1;
    // t=1: store 0x2040 + load 0x2040 (blocks SWB flush on bank 0)
    @(negedge clk);
    lsu_req_load_addr[0]   = 32'h2040; lsu_req_load_va[0] = mk_va(2'd0, 32'h2040);
    lsu_req_store_valid[0] = 1'b1; lsu_req_store_addr[0] = 32'h2040; lsu_req_store_vcolor[0] = 2'd0;
    lsu_req_store_data[0]  = {448'd0, 64'h1111_0000_0000_2040}; lsu_req_store_strb[0] = 64'h0000_0000_0000_00FF;
    lsu_req_store_req_id[0]= 6'h10;
    @(posedge clk); #1;
    // t=2: store 0x2080 + load 0x2040
    @(negedge clk);
    lsu_req_store_addr[0]  = 32'h2080;
    lsu_req_store_data[0]  = {448'd0, 64'h2222_0000_0000_2080};
    lsu_req_store_req_id[0]= 6'h11;
    @(posedge clk); #1;
    // t=3: store 0x2000 (hits in S1, lands in SWB at t=4 right behind 0x2040 & 0x2080!) + load 0x2040
    @(negedge clk);
    lsu_req_store_addr[0]  = 32'h2000;
    lsu_req_store_data[0]  = {448'd0, 64'hDEAD_BEEF_5566_7788};
    lsu_req_store_req_id[0]= 6'h12;
    @(posedge clk); #1;
    // t=4: keep bank 0 busy for 1 more cycle until SYN_EVICT_S1 fires!
    @(negedge clk);
    lsu_req_store_valid[0] = 1'b0;
    @(posedge clk); #1;
    lsu_req_load_valid[0]  = 1'b0;
    // Complete load PA=0x2000 at vcolor=1
    do_load(32'h2000, 2'd1, got);
    if (got !== 64'hDEAD_BEEF_5566_7788) begin
      $display("FAIL T2b: SWB dirty-byte merge lost! got=%h expect=DEADBEEF55667788", got);
      $fatal(1);
    end
    if (l2_mem[32'h2000 >> 6][63:0] !== 64'hDEAD_BEEF_5566_7788) begin
      $display("FAIL T2c: L2 did not receive SWB-merged dirty synonym! l2=%h", l2_mem[32'h2000 >> 6][63:0]);
      $fatal(1);
    end
    $display("PASS Test 2: dcache_swb Dirty-Byte Merge on Synonym Eviction + SWB Clear");

    // -----------------------------------------------------------------------
    // TEST 3: MSHR Dirty-Eviction Race (fast stale L2 R vs slow WB drain)
    // -----------------------------------------------------------------------
    // Set L2 read latency to 1 cycle (super fast stale R arrives while P0->P1->P2->SYN_EVICT runs!)
    // and WB latency to 10 cycles so MSHR MUST discard stale R / drop hold, wait for WB, and re-issue AR!
    cfg_l2_rd_lat = 1;
    cfg_wb_lat    = 10;
    l2_mem[32'h3000 >> 6] = {448'd0, 64'h0000_0000_BAD0_BAD0};
    do_load(32'h3000, 2'd0, got);
    do_store(32'h3000, 2'd0, 64'hABCD_1234_5678_9ABC, 8'hFF);
    step(10); // let SWB flush to data array so dirty line sits in SRAM
    // Now load PA=0x3000 at vcolor=3: speculative AR hits stale 0xBAD0_BAD0 in L2 in 1 cycle,
    // while 3-color probe evicts dirty synonym at vcolor=0 to WB (10 cyc). Must return 0xABCD_1234_5678_9ABC!
    do_load(32'h3000, 2'd3, got);
    if (got !== 64'hABCD_1234_5678_9ABC) begin
      $display("FAIL T3: MSHR dirty-eviction race returned stale data! got=%h expect=ABCD123456789ABC", got);
      $fatal(1);
    end
    $display("PASS Test 3: MSHR Dirty-Eviction Race (Stale R Discard + WB Wait + Clean Re-AR)");

    // -----------------------------------------------------------------------
    // TEST 4: mem_route PTW 4-Color Hit + PTW Cross-Color Dirty-Eviction Race
    // -----------------------------------------------------------------------
    cfg_l2_rd_lat = 2;
    cfg_wb_lat    = 8;
    // 4a: PTW 4-color hit on dirty PTE parked at vcolor=3
    l2_mem[32'h4000 >> 6] = {448'd0, 64'h0000_0000_0000_1111};
    do_load(32'h4000, 2'd3, got);
    do_store(32'h4000, 2'd3, 64'h7777_8888_9999_AAAA, 8'hFF);
    step(4);
    saw_ptw_ev = 1'b0;
    ptw_got    = 64'd0;
    @(negedge clk);
    ptw_walk_req_valid = 1'b1;
    ptw_walk_req_addr  = 32'h4000;
    for (int cyc = 0; cyc < 60 && !saw_ptw_ev; cyc++) begin
      logic gnt_now;
      #1;
      gnt_now = ptw_grant_valid;
      if (ptw_event_valid) begin
        saw_ptw_ev = 1'b1;
        ptw_got    = ptw_event_data;
      end
      @(posedge clk);
      #1;
      if (gnt_now) ptw_walk_req_valid = 1'b0;
    end
    ptw_walk_req_valid = 1'b0;
    if (!saw_ptw_ev || ptw_got !== 64'h7777_8888_9999_AAAA) begin
      $display("FAIL T4a: PTW 4-color hit failed! seen=%0d got=%h", saw_ptw_ev, ptw_got);
      $fatal(1);
    end

    // 4b: PTW cross-color dirty-eviction race (PA=0x4400 dirty at vcolor=3; while PTW starts walking color 0,
    //     trigger 4-way capacity dirty eviction of PA=0x4400 on vcolor=3 -> mem_route snoops dirty_evict,
    //     waits for WB drain to L2, then fetches clean PTE from L2!)
    l2_mem[32'h4400 >> 6] = {448'd0, 64'h0000_0000_0000_2222};
    do_load(32'h4400, 2'd3, got);
    do_store(32'h4400, 2'd3, 64'hBEEF_4400_C0DE_9999, 8'hFF);
    step(6);
    // Start PTW walk for PA=0x4400 AND simultaneously trigger a synonym miss at vcolor=0 to force dirty eviction!
    saw_ptw_ev = 1'b0;
    ptw_got    = 64'd0;
    @(negedge clk);
    ptw_walk_req_valid     = 1'b1;
    ptw_walk_req_addr      = 32'h4400;
    lsu_req_load_valid[0]  = 1'b1;
    lsu_req_load_tlb_ok[0] = 1'b1;
    lsu_req_load_addr[0]   = 32'h4400;
    lsu_req_load_req_id[0] = LD_ID_W'(10'h05);
    lsu_req_load_va[0]     = mk_va(2'd0, 32'h4400);
    for (int cyc = 0; cyc < 160 && !saw_ptw_ev; cyc++) begin
      logic gnt_now, wk_now;
      #1;
      gnt_now = ptw_grant_valid;
      wk_now  = ptw_wakeup_walk;
      if (ptw_event_valid) begin
        saw_ptw_ev = 1'b1;
        ptw_got    = ptw_event_data;
      end
      @(posedge clk);
      #1;
      lsu_req_load_valid[0] = 1'b0;
      if (gnt_now) ptw_walk_req_valid = 1'b0;
      if (wk_now)  ptw_walk_req_valid = 1'b1;
    end
    ptw_walk_req_valid = 1'b0;
    if (!saw_ptw_ev || ptw_got !== 64'hBEEF_4400_C0DE_9999) begin
      $display("FAIL T4b: PTW dirty-eviction race got stale PTE! seen=%0d got=%h expect=BEEF4400C0DE9999",
               saw_ptw_ev, ptw_got);
      $fatal(1);
    end
    step(20);
    $display("PASS Test 4: mem_route PTW 4-Color Hit + Dirty-Eviction Race Protection");

    // -----------------------------------------------------------------------
    // TEST 5: mem_route ICache Cross-Color Dirty-Eviction Race -> icache_resp_l2_stale
    // -----------------------------------------------------------------------
    // Fast WB drain (cfg_wb_lat=0): dirty PA=0x5000 at vcolor=3 is evicted to WB and commits to L2
    // while mem_route is mid-way through its 4-color probe (colors 0..2), so step 3 misses L1D+WB
    // and mem_route sees ic_dirty_evict_seen_q=1 -> asserts icache_resp_l2_stale=1!
    cfg_l2_rd_lat = 2;
    cfg_wb_lat    = 0;
    l2_mem[32'h5040 >> 6] = {448'd0, 64'h0000_0000_0000_0013};
    do_load(32'h5040, 2'd3, got);
    do_store(32'h5040, 2'd3, 64'h0000_0000_1234_5673, 8'hFF);
    do_load(32'h6040, 2'd3, got);
    do_load(32'h7040, 2'd3, got);
    do_load(32'h8040, 2'd3, got);
    step(6);
    // Start 4-way capacity fill (PA=0x9040 at vcolor=3) -> evicts dirty PA=0x5040 ~7 cycles later
    saw_ic_stale = 1'b0;
    @(negedge clk);
    lsu_req_load_valid[0]  = 1'b1;
    lsu_req_load_tlb_ok[0] = 1'b1;
    lsu_req_load_addr[0]   = 32'h9040;
    lsu_req_load_req_id[0] = LD_ID_W'(10'h09);
    lsu_req_load_va[0]     = mk_va(2'd3, 32'h9040);
    @(posedge clk); #1;
    lsu_req_load_valid[0] = 1'b0;
    step(3);
    @(negedge clk);
    icache_req_valid = 1'b1;
    icache_req_addr  = 32'h5040;
    for (int cyc = 0; cyc < 100; cyc++) begin
      @(posedge clk); #1;
      if (icache_resp_valid) begin
        if (icache_resp_l2_stale) begin
          saw_ic_stale     = 1'b1;
          icache_req_valid = 1'b0;
          break;
        end
        if (!icache_resp_retry) begin
          icache_req_valid = 1'b0;
          break;
        end
      end
    end
    icache_req_valid = 1'b0;
    if (!saw_ic_stale) begin
      $display("FAIL T5: mem_route did not assert icache_resp_l2_stale on cross-color dirty eviction!");
      $fatal(1);
    end
    step(15);
    $display("PASS Test 5: mem_route ICache Cross-Color Dirty-Eviction Race -> icache_resp_l2_stale=1");

    // -----------------------------------------------------------------------
    // TEST 6: lp_wcb Same-PA Different-vcolor No-Merge & Drain Serialization
    // -----------------------------------------------------------------------
    // Populate sq[0] (PA=0x6000, VA color=0, word0) and sq[1] (PA=0x6008, VA color=1, word1):
    // Same cache line PA[31:6]=0x180, non-overlapping bytes, DIFFERENT vcolor!
    @(negedge clk);
    wcb_sq[0]       = '0;
    wcb_sq[0].va_v  = 1'b1;
    wcb_sq[0].pa_v  = 1'b1;
    wcb_sq[0].data_v= 1'b1;
    wcb_sq[0].cmt   = 1'b1;
    wcb_sq[0].vaddr = 64'h0000_0000_0000_0000; // vcolor = 0
    wcb_sq[0].paddr = 32'h0000_6000;
    wcb_sq[0].data  = 64'hAAAA_AAAA_AAAA_AAAA;
    wcb_sq[0].func3 = 3'd3; // SD

    wcb_sq[1]       = '0;
    wcb_sq[1].va_v  = 1'b1;
    wcb_sq[1].pa_v  = 1'b1;
    wcb_sq[1].data_v= 1'b1;
    wcb_sq[1].cmt   = 1'b1;
    wcb_sq[1].vaddr = 64'h0000_0000_0000_1000; // vcolor = 1
    wcb_sq[1].paddr = 32'h0000_6008;           // same PA line 0x6000, non-overlapping offset +8!
    wcb_sq[1].data  = 64'hBBBB_BBBB_BBBB_BBBB;
    wcb_sq[1].func3 = 3'd3; // SD

    wcb_win13      = '0;
    wcb_win13[0]   = 1'b1;
    wcb_win13[1]   = 1'b1;
    wcb_head_q     = '0;
    wcb_retry_busy = '0;
    wcb_dcs_v      = '0;
    #1;
    // Cycle 0: rank 0 (vcolor=0) MUST be popped, while rank 1 (same PA, vcolor=1) MUST NOT merge!
    if (wcb_enq_pop !== 4'b0001) begin
      $display("FAIL T6a: lp_wcb illegally merged same-PA different-vcolor stores! enq_pop=%b", wcb_enq_pop);
      $fatal(1);
    end
    // Clock 1: slot 0 allocated with vcolor=0, sq head advances to 1 (vcolor=1 still stalled!)
    @(posedge clk); #1;
    wcb_head_q   = SQW'(1);
    wcb_win13[0] = 1'b0;
    #1;
    if (wcb_enq_pop[0]) begin
      $display("FAIL T6b: lp_wcb admitted different-vcolor store while older vcolor=0 still resident!");
      $fatal(1);
    end
    if (!wcb_req_v[0] || wcb_req_vc[0] !== 2'd0 || wcb_req_strb[0] !== 64'h0000_0000_0000_00FF) begin
      $display("FAIL T6c: lp_wcb did not issue older vcolor=0 store cleanly! v=%0d vc=%0d strb=%h",
               wcb_req_v[0], wcb_req_vc[0], wcb_req_strb[0]);
      $fatal(1);
    end
    // Clock 2: slot 0 transitions to WCB_INFLIGHT; ack with REPLAY_HIT on next cycle
    @(posedge clk); #1;
    @(negedge clk);
    wcb_dcs_v[0]   = 1'b1;
    wcb_dcs_id[0]  = 32'd0;
    wcb_dcs_rep[0] = REPLAY_HIT;
    @(posedge clk); #1;
    wcb_dcs_v[0] = 1'b0;
    // Cycle 3: slot 0 is now INVALID -> younger vcolor=1 store can now enqueue!
    if (wcb_enq_pop !== 4'b0001) begin
      $display("FAIL T6d: younger vcolor=1 store did not enqueue after older freed! enq_pop=%b", wcb_enq_pop);
      $fatal(1);
    end
    @(posedge clk); #1;
    wcb_head_q   = SQW'(2);
    wcb_win13[1] = 1'b0;
    #1;
    if (!wcb_req_v[0] || wcb_req_vc[0] !== 2'd1 || wcb_req_strb[0] !== 64'h0000_0000_0000_FF00) begin
      $display("FAIL T6e: younger vcolor=1 store did not issue cleanly! v=%0d vc=%0d strb=%h",
               wcb_req_v[0], wcb_req_vc[0], wcb_req_strb[0]);
      $fatal(1);
    end
    $display("PASS Test 6: lp_wcb Same-PA Different-vcolor No-Merge & Drain Serialization");

    $display("ALL L1D VIPT EQ TESTS PASSED (6/6)");
    $finish;
  end
endmodule
`default_nettype wire
