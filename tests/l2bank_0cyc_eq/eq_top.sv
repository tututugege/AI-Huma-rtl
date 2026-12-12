// Cycle-by-cycle side-by-side equivalence test: new l2_bank vs baseline l2_bank_ref (main 8bd7caf)
// Covers: empty->push, 1-item simultaneous pop+push, multi-item pop+push, full-queue wrap & saturation,
// dirty eviction, MSHR coalescing (up to 8 waiters), stale_drop, bypass R/W, r_out_q full/wrap,
// mid-run reset recovery, both sim (--assert) and -DSYNTHESIS under --x-initial unique.
`default_nettype none

module eq_top import l2_pkg::*; import ttg_sram_pkg::SRAM_SWEEP_AW; #(
  parameter int NCYC = 50000
);
  localparam logic [L2_BANK_W-1:0] BK = 2'd1;

  logic clk, rst_n;
  logic [SRAM_SWEEP_AW-1:0] rst_sw_addr;
  initial clk = 1'b0;
  always #5 clk = ~clk;

  // Shared inputs to both u_ref and u_dut
  logic                 egress_pop;
  logic                 dn_ar_hs;
  logic [L2_MSHR_W-1:0] dn_ar_hs_slot;
  logic                 dn_ar_cur_v;
  logic [L2_MSHR_W-1:0] dn_ar_cur_slot;
  logic                 dn_r_hs;
  logic [L2_MSHR_W-1:0] dn_r_slot;
  logic [255:0]         dn_r_data;
  logic                 dn_w_last_hs;
  logic [L2_VQD_W-1:0]  dn_w_slot;
  logic                 dn_b_hs;
  logic [L2_VQD_W-1:0]  dn_b_slot;
  logic                 pf_push_v;
  l2_pf_req_t           pf_push_req;
  logic [L2_NW-1:0]     wr_push_v;
  l2_wr_req_t           wr_push_req   [L2_NW];
  logic                 ptw_push_v;
  l2_rd_req_t           ptw_push_req;
  logic [L2_NR-1:0]     rd_push_v;
  l2_rd_req_t           rd_push_req   [L2_NR];

  // Outputs: ref
  logic                 r_rout_valid;
  l2_rout_t             r_rout_head;
  logic [L2_MSHR_N-1:0] r_ar_ptw, r_ar_dem, r_ar_pf;
  logic [31:0]          r_ar_addr  [L2_MSHR_N];
  logic                 r_ar_len   [L2_MSHR_N];
  logic                 r_ar_byp   [L2_MSHR_N];
  logic [L2_VQD_N-1:0]  r_aw_cand;
  logic [31:0]          r_aw_addr  [L2_VQD_N];
  logic                 r_aw_len   [L2_VQD_N];
  logic                 r_aw_byp   [L2_VQD_N];
  logic                 r_vqd_byp  [L2_VQD_N];
  logic [1:0]           r_vqd_bm   [L2_VQD_N];
  logic [3:0]           r_vqd_bid  [L2_VQD_N];
  logic [511:0]         r_vqd_wd   [L2_VQD_N];
  logic [63:0]          r_vqd_ws   [L2_VQD_N];
  logic                 r_s3_v, r_s3_pf, r_s3_bop, r_s4_v, r_s4_pf, r_s4_bop;
  logic [L2_LINE_W-1:0] r_s3_ln, r_s4_ln, r_fill_ln, r_ev_ln;
  logic [11:0]          r_s3_pch, r_s4_pch;
  logic                 r_fill_v, r_fill_pf, r_ev_v, r_bg_sent, r_pf_room;
  logic [2:0]           r_wr_cnt;
  logic [3:0]           r_ptw_cnt, r_rd_cnt;

  // Outputs: dut
  logic                 d_rout_valid;
  l2_rout_t             d_rout_head;
  logic [L2_MSHR_N-1:0] d_ar_ptw, d_ar_dem, d_ar_pf;
  logic [31:0]          d_ar_addr  [L2_MSHR_N];
  logic                 d_ar_len   [L2_MSHR_N];
  logic                 d_ar_byp   [L2_MSHR_N];
  logic [L2_VQD_N-1:0]  d_aw_cand;
  logic [31:0]          d_aw_addr  [L2_VQD_N];
  logic                 d_aw_len   [L2_VQD_N];
  logic                 d_aw_byp   [L2_VQD_N];
  logic                 d_vqd_byp  [L2_VQD_N];
  logic [1:0]           d_vqd_bm   [L2_VQD_N];
  logic [3:0]           d_vqd_bid  [L2_VQD_N];
  logic [511:0]         d_vqd_wd   [L2_VQD_N];
  logic [63:0]          d_vqd_ws   [L2_VQD_N];
  logic                 d_s3_v, d_s3_pf, d_s3_bop, d_s4_v, d_s4_pf, d_s4_bop;
  logic [L2_LINE_W-1:0] d_s3_ln, d_s4_ln, d_fill_ln, d_ev_ln;
  logic [11:0]          d_s3_pch, d_s4_pch;
  logic                 d_fill_v, d_fill_pf, d_ev_v, d_bg_sent, d_pf_room;
  logic [2:0]           d_wr_cnt;
  logic [3:0]           d_ptw_cnt, d_rd_cnt;

  l2_bank_ref #(.BANK_ID(BK)) u_ref (
    .clk, .rst_n, .rst_sw_addr, .egress_pop,
    .rout_valid        (r_rout_valid),
    .rout_head         (r_rout_head),
    .dn_ar_hs, .dn_ar_hs_slot, .dn_ar_cur_v, .dn_ar_cur_slot,
    .dn_r_hs, .dn_r_slot, .dn_r_data,
    .dn_w_last_hs, .dn_w_slot, .dn_b_hs, .dn_b_slot,
    .mshr_ar_cand_ptw  (r_ar_ptw),
    .mshr_ar_cand_dem  (r_ar_dem),
    .mshr_ar_cand_pf   (r_ar_pf),
    .mshr_ar_addr      (r_ar_addr),
    .mshr_ar_len       (r_ar_len),
    .mshr_ar_byp       (r_ar_byp),
    .vqd_aw_cand       (r_aw_cand),
    .vqd_aw_addr       (r_aw_addr),
    .vqd_aw_len        (r_aw_len),
    .vqd_aw_byp        (r_aw_byp),
    .vqd_q_byp         (r_vqd_byp),
    .vqd_byp_master    (r_vqd_bm),
    .vqd_byp_id        (r_vqd_bid),
    .vqd_wdata_q       (r_vqd_wd),
    .vqd_strb_q        (r_vqd_ws),
    .pf_s3_trig_v      (r_s3_v),
    .pf_s3_trig_pf     (r_s3_pf),
    .pf_s3_trig_bop_pf (r_s3_bop),
    .pf_s3_trig_line   (r_s3_ln),
    .pf_s3_trig_pch    (r_s3_pch),
    .pf_s4_trig_v      (r_s4_v),
    .pf_s4_trig_pf     (r_s4_pf),
    .pf_s4_trig_bop_pf (r_s4_bop),
    .pf_s4_trig_line   (r_s4_ln),
    .pf_s4_trig_pch    (r_s4_pch),
    .pf_fill_v         (r_fill_v),
    .pf_fill_pf        (r_fill_pf),
    .pf_fill_line      (r_fill_ln),
    .pf_evict_v        (r_ev_v),
    .pf_evict_line     (r_ev_ln),
    .pf_bingo_sent     (r_bg_sent),
    .pf_q_has_room     (r_pf_room),
    .pf_push_v, .pf_push_req,
    .wr_q_cnt_p        (r_wr_cnt),
    .ptw_q_cnt_p       (r_ptw_cnt),
    .rd_q_cnt_p        (r_rd_cnt),
    .wr_push_v, .wr_push_req,
    .ptw_push_v, .ptw_push_req,
    .rd_push_v, .rd_push_req
  );

  l2_bank #(.BANK_ID(BK)) u_dut (
    .clk, .rst_n, .rst_sw_addr, .egress_pop,
    .rout_valid        (d_rout_valid),
    .rout_head         (d_rout_head),
    .dn_ar_hs, .dn_ar_hs_slot, .dn_ar_cur_v, .dn_ar_cur_slot,
    .dn_r_hs, .dn_r_slot, .dn_r_data,
    .dn_w_last_hs, .dn_w_slot, .dn_b_hs, .dn_b_slot,
    .mshr_ar_cand_ptw  (d_ar_ptw),
    .mshr_ar_cand_dem  (d_ar_dem),
    .mshr_ar_cand_pf   (d_ar_pf),
    .mshr_ar_addr      (d_ar_addr),
    .mshr_ar_len       (d_ar_len),
    .mshr_ar_byp       (d_ar_byp),
    .vqd_aw_cand       (d_aw_cand),
    .vqd_aw_addr       (d_aw_addr),
    .vqd_aw_len        (d_aw_len),
    .vqd_aw_byp        (d_aw_byp),
    .vqd_q_byp         (d_vqd_byp),
    .vqd_byp_master    (d_vqd_bm),
    .vqd_byp_id        (d_vqd_bid),
    .vqd_wdata_q       (d_vqd_wd),
    .vqd_strb_q        (d_vqd_ws),
    .pf_s3_trig_v      (d_s3_v),
    .pf_s3_trig_pf     (d_s3_pf),
    .pf_s3_trig_bop_pf (d_s3_bop),
    .pf_s3_trig_line   (d_s3_ln),
    .pf_s3_trig_pch    (d_s3_pch),
    .pf_s4_trig_v      (d_s4_v),
    .pf_s4_trig_pf     (d_s4_pf),
    .pf_s4_trig_bop_pf (d_s4_bop),
    .pf_s4_trig_line   (d_s4_ln),
    .pf_s4_trig_pch    (d_s4_pch),
    .pf_fill_v         (d_fill_v),
    .pf_fill_pf        (d_fill_pf),
    .pf_fill_line      (d_fill_ln),
    .pf_evict_v        (d_ev_v),
    .pf_evict_line     (d_ev_ln),
    .pf_bingo_sent     (d_bg_sent),
    .pf_q_has_room     (d_pf_room),
    .pf_push_v, .pf_push_req,
    .wr_q_cnt_p        (d_wr_cnt),
    .ptw_q_cnt_p       (d_ptw_cnt),
    .rd_q_cnt_p        (d_rd_cnt),
    .wr_push_v, .wr_push_req,
    .ptw_push_v, .ptw_push_req,
    .rd_push_v, .rd_push_req
  );

  // Downstream tracker (protocol-legal AR->R and AW/W->B responder with controllable latency)
  logic                 ar_act;
  logic [L2_MSHR_W-1:0] ar_slot;
  logic                 r_inflight [L2_MSHR_N];
  logic                 r_len      [L2_MSHR_N];
  logic [1:0]           r_rem      [L2_MSHR_N];
  int                   r_dly      [L2_MSHR_N];

  logic                 w_inflight [L2_VQD_N];
  int                   b_dly      [L2_VQD_N];

  int unsigned rng;
  function automatic int unsigned next_rng();
    rng = rng * 32'd1664525 + 32'd1013904223;
    return rng;
  endfunction

  function automatic logic [31:0] mk_addr(input logic [14:0] tag, input logic [8:0] set_i, input logic [5:0] off);
    return {tag, set_i, BK, off};
  endfunction

  function automatic l2_rd_req_t mk_rd(
    input logic [1:0]  m,
    input logic [31:0] a,
    input logic [7:0]  sz,
    input logic [3:0]  id,
    input logic        byp,
    input logic [11:0] pch
  );
    return '{master: m, addr: a, total_size: sz, id: id, is_bypass: byp, pc_hash: pch};
  endfunction

  function automatic l2_wr_req_t mk_wr(
    input logic [1:0]   m,
    input logic [31:0]  a,
    input logic [7:0]   sz,
    input logic [3:0]   id,
    input logic         byp,
    input logic [511:0] wd,
    input logic [63:0]  ws
  );
    return '{master: m, addr: a, total_size: sz, id: id, is_bypass: byp, wdata: wd, strb: ws};
  endfunction

  // Coverage & error counters
  longint unsigned cyc_cnt;
  longint unsigned cov_rd_1to1, cov_rd_full_sat, cov_wr_full_sat, cov_ptw_full_sat, cov_pf_full_rej;
  longint unsigned cov_evicts, cov_fills, cov_s4_trigs, cov_rout_pops, cov_resets;
  int mismatches;

  task automatic clear_inputs();
    egress_pop     = 1'b0;
    dn_ar_hs       = 1'b0;
    dn_ar_hs_slot  = '0;
    dn_ar_cur_v    = 1'b0;
    dn_ar_cur_slot = '0;
    dn_r_hs        = 1'b0;
    dn_r_slot      = '0;
    dn_r_data      = '0;
    dn_w_last_hs   = 1'b0;
    dn_w_slot      = '0;
    dn_b_hs        = 1'b0;
    dn_b_slot      = '0;
    pf_push_v      = 1'b0;
    pf_push_req    = '0;
    wr_push_v      = '0;
    for (int w = 0; w < L2_NW; w++) wr_push_req[w] = '0;
    ptw_push_v     = 1'b0;
    ptw_push_req   = '0;
    rd_push_v      = '0;
    for (int k = 0; k < L2_NR; k++) rd_push_req[k] = '0;
  endtask

  task automatic reset_downstream();
    ar_act  = 1'b0;
    ar_slot = '0;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      r_inflight[i] = 1'b0;
      r_len[i]      = 1'b0;
      r_rem[i]      = 2'd0;
      r_dly[i]      = 0;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      w_inflight[v] = 1'b0;
      b_dly[v]      = 0;
    end
  endtask

  task automatic do_reset(input int hold_cyc);
    clear_inputs();
    reset_downstream();
    rst_n = 1'b0;
    for (int c = 0; c < hold_cyc; c++) begin
      rst_sw_addr = SRAM_SWEEP_AW'(c);
      @(posedge clk);
    end
    @(negedge clk);
    rst_n = 1'b1;
    cov_resets++;
  endtask

  task automatic check_outputs(input string tag);
    #1;
    if (d_rout_valid !== r_rout_valid) begin
      if (mismatches < 20) $display("MISMATCH [%s] cyc=%0d rout_valid dut=%b ref=%b", tag, cyc_cnt, d_rout_valid, r_rout_valid);
      mismatches++;
    end
    if (r_rout_valid && (d_rout_head !== r_rout_head)) begin
      if (mismatches < 20) $display("MISMATCH [%s] cyc=%0d rout_head dut=%h ref=%h", tag, cyc_cnt, d_rout_head, r_rout_head);
      mismatches++;
    end
    if ((d_ar_ptw !== r_ar_ptw) || (d_ar_dem !== r_ar_dem) || (d_ar_pf !== r_ar_pf)) begin
      if (mismatches < 20)
        $display("MISMATCH [%s] cyc=%0d ar_cand dut=(%b,%b,%b) ref=(%b,%b,%b)",
                 tag, cyc_cnt, d_ar_ptw, d_ar_dem, d_ar_pf, r_ar_ptw, r_ar_dem, r_ar_pf);
      mismatches++;
    end
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if ((d_ar_addr[i] !== r_ar_addr[i]) || (d_ar_len[i] !== r_ar_len[i]) || (d_ar_byp[i] !== r_ar_byp[i])) begin
        if (mismatches < 20)
          $display("MISMATCH [%s] cyc=%0d mshr[%0d] ar dut=(%h,%b,%b) ref=(%h,%b,%b)",
                   tag, cyc_cnt, i, d_ar_addr[i], d_ar_len[i], d_ar_byp[i], r_ar_addr[i], r_ar_len[i], r_ar_byp[i]);
        mismatches++;
      end
    end
    if (d_aw_cand !== r_aw_cand) begin
      if (mismatches < 20) $display("MISMATCH [%s] cyc=%0d vqd_aw_cand dut=%b ref=%b", tag, cyc_cnt, d_aw_cand, r_aw_cand);
      mismatches++;
    end
    for (int v = 0; v < L2_VQD_N; v++) begin
      if ((d_aw_addr[v] !== r_aw_addr[v]) || (d_aw_len[v] !== r_aw_len[v]) ||
          (d_aw_byp[v]  !== r_aw_byp[v])  || (d_vqd_byp[v] !== r_vqd_byp[v]) ||
          (d_vqd_bm[v]  !== r_vqd_bm[v])  || (d_vqd_bid[v] !== r_vqd_bid[v])) begin
        if (mismatches < 20) $display("MISMATCH [%s] cyc=%0d vqd[%0d] ctrl", tag, cyc_cnt, v);
        mismatches++;
      end
      if (r_aw_cand[v] && ((d_vqd_wd[v] !== r_vqd_wd[v]) || (d_vqd_ws[v] !== r_vqd_ws[v]))) begin
        if (mismatches < 20) $display("MISMATCH [%s] cyc=%0d vqd[%0d] wdata/strb", tag, cyc_cnt, v);
        mismatches++;
      end
    end
    if ((d_s3_v !== r_s3_v) || (d_s3_pf !== r_s3_pf) || (d_s3_bop !== r_s3_bop) ||
        (d_s3_ln !== r_s3_ln) || (d_s3_pch !== r_s3_pch) ||
        (d_s4_v !== r_s4_v) || (d_s4_pf !== r_s4_pf) || (d_s4_bop !== r_s4_bop) ||
        (d_s4_ln !== r_s4_ln) || (d_s4_pch !== r_s4_pch) ||
        (d_fill_v !== r_fill_v) || (d_fill_pf !== r_fill_pf) || (d_fill_ln !== r_fill_ln) ||
        (d_ev_v !== r_ev_v) || (d_ev_ln !== r_ev_ln) || (d_bg_sent !== r_bg_sent) ||
        (d_pf_room !== r_pf_room)) begin
      if (mismatches < 20)
        $display("MISMATCH [%s] cyc=%0d pf/trig s3=(%b/%b) s4=(%b/%b) fill=(%b/%b) ev=(%b/%b) room=(%b/%b)",
                 tag, cyc_cnt, d_s3_v, r_s3_v, d_s4_v, r_s4_v, d_fill_v, r_fill_v, d_ev_v, r_ev_v, d_pf_room, r_pf_room);
      mismatches++;
    end
    if ((d_wr_cnt !== r_wr_cnt) || (d_ptw_cnt !== r_ptw_cnt) || (d_rd_cnt !== r_rd_cnt)) begin
      if (mismatches < 20)
        $display("MISMATCH [%s] cyc=%0d q_cnt dut=(%0d,%0d,%0d) ref=(%0d,%0d,%0d)",
                 tag, cyc_cnt, d_wr_cnt, d_ptw_cnt, d_rd_cnt, r_wr_cnt, r_ptw_cnt, r_rd_cnt);
      mismatches++;
    end
    if (r_ev_v)   cov_evicts++;
    if (r_fill_v) cov_fills++;
    if (r_s4_v)   cov_s4_trigs++;
  endtask

  // Drive legal downstream AR/R/W/B handshakes (stall_dn=1 pauses downstream completions to create pressure)
  task automatic drive_downstream(input bit stall_dn, input int max_lat);
    int unsigned r0;
    logic [L2_MSHR_N-1:0] cand_ar;
    int pick_ar, pick_r, pick_w, pick_b;

    dn_ar_hs       = 1'b0;
    dn_ar_hs_slot  = '0;
    dn_ar_cur_v    = ar_act;
    dn_ar_cur_slot = ar_slot;
    dn_r_hs        = 1'b0;
    dn_r_slot      = '0;
    dn_r_data      = '0;
    dn_w_last_hs   = 1'b0;
    dn_w_slot      = '0;
    dn_b_hs        = 1'b0;
    dn_b_slot      = '0;

    // 1) If AR active, optionally complete AR handshake
    if (ar_act && !stall_dn) begin
      r0 = next_rng();
      if ((r0 & 3) != 0) begin
        dn_ar_hs          = 1'b1;
        dn_ar_hs_slot     = ar_slot;
        r_inflight[ar_slot] = 1'b1;
        r_len[ar_slot]    = r_ar_len[ar_slot];
        r_rem[ar_slot]    = r_ar_len[ar_slot] ? 2'd2 : 2'd1;
        r_dly[ar_slot]    = int'(next_rng() % max_lat);
        ar_act            = 1'b0;
      end
    end

    // 2) If no AR active, pick a new candidate from r_ar_{ptw,dem,pf}
    if (!ar_act) begin
      cand_ar = (r_ar_ptw != '0) ? r_ar_ptw : (r_ar_dem != '0) ? r_ar_dem : r_ar_pf;
      pick_ar = -1;
      for (int i = 0; i < L2_MSHR_N; i++) begin
        if (cand_ar[i] && !r_inflight[i] && (pick_ar < 0)) pick_ar = i;
      end
      if (pick_ar >= 0) begin
        ar_act         = 1'b1;
        ar_slot        = L2_MSHR_W'(pick_ar);
        dn_ar_cur_v    = 1'b1;
        dn_ar_cur_slot = ar_slot;
      end
    end

    // 3) Return one R beat if ready
    pick_r = -1;
    for (int i = 0; i < L2_MSHR_N; i++) begin
      if (r_inflight[i]) begin
        if (r_dly[i] > 0) r_dly[i]--;
        else if (!stall_dn && (pick_r < 0)) pick_r = i;
      end
    end
    if (pick_r >= 0) begin
      dn_r_hs   = 1'b1;
      dn_r_slot = L2_MSHR_W'(pick_r);
      for (int w = 0; w < 8; w++) dn_r_data[w*32 +: 32] = next_rng();
      r_rem[pick_r] = r_rem[pick_r] - 2'd1;
      if (r_rem[pick_r] == 2'd0) r_inflight[pick_r] = 1'b0;
    end

    // 4) Accept one VQD AW+W_last
    pick_w = -1;
    for (int v = 0; v < L2_VQD_N; v++) begin
      if (r_aw_cand[v] && !w_inflight[v] && (pick_w < 0)) pick_w = v;
    end
    if ((pick_w >= 0) && !stall_dn) begin
      r0 = next_rng();
      if ((r0 & 1) == 0) begin
        dn_w_last_hs       = 1'b1;
        dn_w_slot          = L2_VQD_W'(pick_w);
        w_inflight[pick_w] = 1'b1;
        b_dly[pick_w]      = int'(next_rng() % max_lat);
      end
    end

    // 5) Complete one B response
    pick_b = -1;
    for (int v = 0; v < L2_VQD_N; v++) begin
      if (w_inflight[v]) begin
        if (b_dly[v] > 0) b_dly[v]--;
        else if (!stall_dn && (pick_b < 0)) pick_b = v;
      end
    end
    if (pick_b >= 0) begin
      dn_b_hs            = 1'b1;
      dn_b_slot          = L2_VQD_W'(pick_b);
      w_inflight[pick_b] = 1'b0;
    end
  endtask

  task automatic step_cyc(input string tag);
    // Check combinational outputs before clock edge, then advance clock
    check_outputs(tag);
    if (r_rout_valid && egress_pop) cov_rout_pops++;
    if ((r_rd_cnt == 4'd1) && (|rd_push_v)) cov_rd_1to1++;
    if ((r_rd_cnt == 4'd8) && (&rd_push_v)) cov_rd_full_sat++;
    if ((r_wr_cnt == 3'd4) && (&wr_push_v)) cov_wr_full_sat++;
    if ((r_ptw_cnt == 4'd8) && ptw_push_v)  cov_ptw_full_sat++;
    if (!r_pf_room && pf_push_v)            cov_pf_full_rej++;
    @(posedge clk);
    @(negedge clk);
    cyc_cnt++;
    if (mismatches >= 20) begin
      $display("ABORT: reached %0d mismatches at cyc=%0d", mismatches, cyc_cnt);
      $fatal(1);
    end
  endtask

  // Helper to generate random 512b write data
  function automatic logic [511:0] rand512();
    logic [511:0] d;
    for (int i = 0; i < 16; i++) d[i*32 +: 32] = next_rng();
    return d;
  endfunction

  initial begin
    rng              = 32'h2026_1212;
    cyc_cnt          = 0;
    mismatches       = 0;
    cov_rd_1to1      = 0;
    cov_rd_full_sat  = 0;
    cov_wr_full_sat  = 0;
    cov_ptw_full_sat = 0;
    cov_pf_full_rej  = 0;
    cov_evicts       = 0;
    cov_fills        = 0;
    cov_s4_trigs     = 0;
    cov_rout_pops    = 0;
    cov_resets       = 0;

    // Initial full SRAM sweep reset (DEPTH=512 -> 520 cycles)
    do_reset(520);

    // =========================================================================
    // Phase 1: Directed Corner Tests
    // =========================================================================

    // 1A: Empty -> 1-item -> simultaneous pop+push (1->1 bypass) on rd_q (both port 0 and late port 3!)
    for (int rep = 0; rep < 12; rep++) begin
      clear_inputs();
      drive_downstream(1'b0, 2);
      egress_pop     = 1'b1;
      if (rep[0]) begin
        rd_push_v      = 4'b1000;
        rd_push_req[3] = mk_rd(2'd1, mk_addr(15'(rep + 1), 9'(rep), 6'd0), 8'd63, 4'(rep), 1'b0, 12'(rep * 7));
      end else begin
        rd_push_v      = 4'b0001;
        rd_push_req[0] = mk_rd(2'd1, mk_addr(15'(rep + 1), 9'(rep), 6'd0), 8'd63, 4'(rep), 1'b0, 12'(rep * 7));
      end
      step_cyc("dir_rd_1to1");
    end

    // Drain, then empty -> port 3 only (4'b1000) burst of 1-to-1s
    for (int c = 0; c < 20; c++) begin
      clear_inputs();
      drive_downstream(1'b0, 2);
      egress_pop = 1'b1;
      step_cyc("dir_drain1");
    end
    for (int rep = 0; rep < 6; rep++) begin
      clear_inputs();
      drive_downstream(1'b0, 2);
      egress_pop     = 1'b1;
      rd_push_v      = 4'b1000;
      rd_push_req[3] = mk_rd(2'd1, mk_addr(15'(rep + 30), 9'(rep + 4), 6'd0), 8'd63, 4'(rep), 1'b0, 12'(rep * 11));
      step_cyc("dir_rd_p3_only");
    end

    // Drain
    for (int c = 0; c < 20; c++) begin
      clear_inputs();
      drive_downstream(1'b0, 2);
      egress_pop = 1'b1;
      step_cyc("dir_drain2");
    end

    // 1B: Empty -> 4-push burst & full rd_q (8/8) simultaneous pop + 4-push over-saturation & wrap
    for (int c = 0; c < 40; c++) begin
      clear_inputs();
      drive_downstream((c < 18), 3); // hold downstream initially to fill MSHRs & backpressure rd_q to 8/8
      egress_pop = (c >= 18);
      rd_push_v  = 4'b1111;
      for (int k = 0; k < L2_NR; k++) begin
        rd_push_req[k] = mk_rd(2'(k & 3), mk_addr(15'((c * 4 + k) % 16), 9'((c + k) & 3), 6'd0),
                               8'd63, 4'(c + k), (k == 3), 12'(c * 13 + k));
      end
      step_cyc("dir_rd_full_wrap");
    end

    // 1C: Full wr_q (4/4) simultaneous pop + 2-push on same wrapped slot + dirty evictions (10 tags to set 0!)
    for (int c = 0; c < 50; c++) begin
      clear_inputs();
      drive_downstream((c < 20), 2);
      egress_pop = 1'b1;
      wr_push_v  = (c < 35) ? 2'b11 : 2'b00;
      wr_push_req[0] = mk_wr(2'd0, mk_addr(15'(c % 12), 9'd0, 6'd0), 8'd63, 4'(c), 1'b0,
                             rand512(), 64'hFFFF_FFFF_FFFF_FFFF);
      wr_push_req[1] = mk_wr(2'd1, mk_addr(15'((c + 5) % 12), 9'd0, 6'd0), 8'd15, 4'(c + 1), (c[0]),
                             rand512(), 64'h0000_0000_00FF_FFFF);
      step_cyc("dir_wr_full_evict");
    end

    // 1D: Full ptw_q (8/8) + Full pf_q (8/8) + pf_dup on 1-item pop+push + stale_drop + MSHR 8-waiter merge
    for (int c = 0; c < 50; c++) begin
      clear_inputs();
      drive_downstream((c < 16), 3);
      egress_pop   = 1'b1;
      ptw_push_v   = (c < 24);
      ptw_push_req = mk_rd(2'd2, mk_addr(15'(c % 3), 9'd2, 6'd0), 8'd63, 4'(c), 1'b0, 12'd0);
      pf_push_v    = (c < 30);
      pf_push_req  = '{line: {15'(c % 10), 9'd3, BK}, from_bingo: c[0]};
      // Trigger stale_drop by writing to same line as pure prefetch
      if (c == 25) begin
        wr_push_v[0]   = 1'b1;
        wr_push_req[0] = mk_wr(2'd0, mk_addr(15'd1, 9'd3, 6'd0), 8'd63, 4'd9, 1'b0,
                               rand512(), 64'hFFFF_FFFF_FFFF_FFFF);
      end
      step_cyc("dir_ptw_pf_stale");
    end

    // 1E: Bypass reads (1-beat & 2-beat, hit & miss) + r_out_q full backpressure
    for (int c = 0; c < 60; c++) begin
      clear_inputs();
      drive_downstream(1'b0, 2);
      egress_pop = (c >= 30); // stall egress to fill r_out_q to 16
      if (c < 25) begin
        rd_push_v[0]   = 1'b1;
        rd_push_req[0] = mk_rd(2'd3, mk_addr(15'(c % 4), 9'd0, {c[2:0], 3'b000}),
                               c[0] ? 8'd63 : 8'd7, 4'(c), 1'b1, 12'd0);
      end
      step_cyc("dir_byp_rout_full");
    end

    // 1F: Directed pure-prefetch -> DCache demand MSHR merge (s4_trig_v with from_bingo=0 & 1)
    for (int bg = 0; bg < 2; bg++) begin
      // Drain demand queues so prefetch can issue from pf_q
      for (int c = 0; c < 15; c++) begin
        clear_inputs();
        drive_downstream(1'b0, 2);
        egress_pop = 1'b1;
        step_cyc("dir_s4_drain");
      end
      // Push 1 prefetch for fresh tag (20 + bg) into set 5
      clear_inputs();
      drive_downstream(1'b1, 2);
      egress_pop  = 1'b1;
      pf_push_v   = 1'b1;
      pf_push_req = '{line: {15'(20 + bg), 9'd5, BK}, from_bingo: bg[0]};
      step_cyc("dir_s4_pf_push");
      // Let PF travel S0->S1->S2 and allocate MSHR while holding downstream
      for (int c = 0; c < 6; c++) begin
        clear_inputs();
        drive_downstream(1'b1, 2);
        egress_pop = 1'b1;
        step_cyc("dir_s4_pf_alloc");
      end
      // Issue DCache demand read (master=1) to same line -> merges into pure-PF MSHR & fires s4_trig!
      clear_inputs();
      drive_downstream(1'b1, 2);
      egress_pop     = 1'b1;
      rd_push_v[0]   = 1'b1;
      rd_push_req[0] = mk_rd(2'(L2_M_DCACHE_R), mk_addr(15'(20 + bg), 9'd5, 6'd0),
                             8'd63, 4'(bg + 3), 1'b0, 12'(12'h3a0 + 12'(bg)));
      step_cyc("dir_s4_dem_push");
      // Complete refill
      for (int c = 0; c < 15; c++) begin
        clear_inputs();
        drive_downstream(1'b0, 2);
        egress_pop = 1'b1;
        step_cyc("dir_s4_complete");
      end
    end

    // =========================================================================
    // Phase 2: Heavy Randomized Stress (NCYC cycles across 5 profiles + mid-run reset)
    // =========================================================================
    for (int c = 0; c < NCYC; c++) begin
      int prof;
      int unsigned r0, r1;
      bit stall_dn;

      // Mid-run reset at half-way mark to verify clean recovery of one-hot pointers & fronts
      if (c == (NCYC / 2)) begin
        do_reset(520);
      end

      prof = (c / 2000) % 5;
      clear_inputs();

      r0       = next_rng();
      stall_dn = (prof == 1) ? ((r0 & 3) != 0) : (prof == 2) ? ((r0 & 1) == 0) : ((r0 & 7) == 0);
      drive_downstream(stall_dn, (prof == 1) ? 8 : 4);

      r0 = next_rng();
      egress_pop = (prof == 2) ? ((r0 & 7) == 0) : ((r0 & 3) != 0);

      // Upstream rd_push (all 16 bitmasks including burst 4'b1111 and sparse 1-item churn)
      r0 = next_rng();
      if (prof == 1)      rd_push_v = r0[3:0] | {4{(r0[7:5] == 3'd0)}}; // frequent 4'b1111 bursts
      else if (prof == 3) rd_push_v = (r0[7:6] == 2'd0) ? (4'd1 << r0[1:0]) : 4'b0000; // sparse 1-item churn
      else if (prof == 4) rd_push_v = (r0[7:5] == 3'd0) ? (4'd1 << r0[1:0]) : 4'b0000; // light rd so pf_q issues
      else                rd_push_v = r0[3:0];

      for (int k = 0; k < L2_NR; k++) begin
        logic [14:0] tg;
        logic [8:0]  st;
        logic        byp;
        r1  = next_rng();
        tg  = (prof == 0 || prof == 1) ? {11'd0, r1[3:0]} : {12'd0, r1[2:0]};
        st  = (prof == 0) ? {7'd0, r1[5:4]} : {6'd0, r1[6:4]};
        byp = (r1[15:13] == 3'd0);
        rd_push_req[k] = mk_rd(r1[9:8], mk_addr(tg, st, byp ? r1[21:16] : 6'd0),
                               byp ? (r1[22] ? 8'd63 : 8'd7) : 8'd63,
                               r1[13:10], byp, r1[31:20]);
      end

      // Upstream wr_push
      r0 = next_rng();
      if (prof == 0 || prof == 1) wr_push_v = r0[1:0] | {2{(r0[5:3] == 3'd0)}};
      else if (prof == 4)         wr_push_v = 2'b00; // let pf_q drain & trigger s4_trig
      else                        wr_push_v = (r0[7:6] == 2'd0) ? (2'd1 << r0[0]) : 2'b00;
      for (int w = 0; w < L2_NW; w++) begin
        logic [14:0] tg;
        logic [8:0]  st;
        logic        byp;
        r1  = next_rng();
        tg  = (prof == 0 || prof == 1) ? {11'd0, r1[3:0]} : {12'd0, r1[2:0]};
        st  = (prof == 0) ? {7'd0, r1[5:4]} : {6'd0, r1[6:4]};
        byp = (r1[12:10] == 3'd0);
        wr_push_req[w] = mk_wr(2'(w), mk_addr(tg, st, byp ? r1[21:16] : 6'd0),
                               byp ? (r1[22] ? 8'd63 : 8'd7) : 8'd63,
                               r1[9:6], byp,
                               {16{r1}}, byp ? {32'd0, r1} : 64'hFFFF_FFFF_FFFF_FFFF);
      end

      // Upstream ptw_push
      r0 = next_rng();
      ptw_push_v = (prof == 1) ? ((r0 & 1) == 0) : (prof == 4) ? 1'b0 : ((r0 & 7) == 0);
      if (ptw_push_v) begin
        r1 = next_rng();
        ptw_push_req = mk_rd(2'd2, mk_addr({11'd0, r1[3:0]}, {7'd0, r1[5:4]}, 6'd0),
                             8'd63, r1[9:6], 1'b0, 12'd0);
      end

      // Upstream pf_push
      r0 = next_rng();
      pf_push_v = (prof == 4) ? ((r0 & 1) == 0) : ((r0 & 3) == 0);
      if (pf_push_v) begin
        r1 = next_rng();
        pf_push_req = '{line: {{11'd0, r1[3:0]}, {7'd0, r1[5:4]}, BK}, from_bingo: r1[8]};
      end

      step_cyc("rand");
    end

    if (mismatches == 0) begin
      $display("PASS l2bank_0cyc_eq: cyc=%0d resets=%0d rd_1to1=%0d rd_full_sat=%0d wr_full_sat=%0d ptw_full_sat=%0d pf_full_rej=%0d evicts=%0d fills=%0d s4_trigs=%0d rout_pops=%0d mismatches=0",
               cyc_cnt, cov_resets, cov_rd_1to1, cov_rd_full_sat, cov_wr_full_sat,
               cov_ptw_full_sat, cov_pf_full_rej, cov_evicts, cov_fills, cov_s4_trigs, cov_rout_pops);
      $finish;
    end else begin
      $display("FAIL l2bank_0cyc_eq: %0d mismatches", mismatches);
      $fatal(1);
    end
  end
endmodule

`default_nettype wire
